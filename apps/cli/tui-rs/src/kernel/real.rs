use std::ffi::c_void;
use std::io::Write;
use std::mem::size_of;
use std::path::Path;
use std::path::PathBuf;
use std::process::Child;
use std::process::Command;
use std::ptr;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::thread::JoinHandle;

use agentcore_sys as sys;
use agentcore_sys::raw;

use super::CoreEvent;
use super::Kernel;
use super::KernelMsg;
use super::KernelSink;
use super::RunEnd;
use super::RunOutcome;
use super::SessionInfo;
use super::StopReason;
use super::UiRequest;
use super::UiResponse;
use super::event::SavedMessage;
use super::event::SavedPage;
use super::protections::AbandonedNotice;
use super::protections::Reopen;
use super::protections::ReopenSteps;
use super::protections::RunJournal;
use super::protections::RunSource;
use super::protections::StallGate;
use crate::app::load_failure::FailedStart;
use sharing::SyncGate;

mod sharing;

const SAVED_PAGE: usize = 1000;
const MAX_GOAL_FILE_BYTES: u64 = 64 * 1024;
pub const CREDENTIAL_ORIGIN: &str = "from shell";

pub const RUN_STACK_BYTES: usize = 64 * 1024 * 1024;
pub const DEFAULT_MAX_TURNS: u32 = 400;

pub fn max_turns_from(value: Option<&str>) -> u32 {
    value
        .and_then(|v| v.parse().ok())
        .unwrap_or(DEFAULT_MAX_TURNS)
}

pub fn kernel_log(verbose: bool, stderr_is_terminal: bool) -> KernelLog {
    match (stderr_is_terminal, verbose) {
        (true, _) => KernelLog::Suppressed,
        (false, true) => KernelLog::Verbose,
        (false, false) => KernelLog::Stderr,
    }
}

pub fn kg_service(
    named: Option<std::ffi::OsString>,
    install: Option<&std::path::Path>,
    path: Option<std::ffi::OsString>,
) -> Option<PathBuf> {
    if named.is_none()
        && let Some(dir) = install
    {
        let beside = dir.join(super::CLI_PROGRAM);
        if beside.is_file() {
            return Some(beside);
        }
    }
    let program = super::without_verbatim(PathBuf::from(
        named.unwrap_or_else(|| super::CLI_PROGRAM.into()),
    ));
    if program.is_absolute() {
        return program.is_file().then_some(program);
    }
    if program.components().count() > 1 {
        return None;
    }
    std::env::split_paths(&path?)
        .map(|dir| super::without_verbatim(dir.join(&program)))
        .find(|candidate| candidate.is_absolute() && candidate.is_file())
}

pub fn cost_budget_from(value: Option<&str>) -> Option<f64> {
    value
        .and_then(|v| v.parse::<f64>().ok())
        .filter(|b| *b > 0.0)
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct SessionSwitches {
    pub project_instructions: bool,
    pub background_job_notifications: bool,
    pub session_start_date: bool,
    pub configured_mcp: bool,
    pub defer_mcp_tools: bool,
    pub model_tiers: Option<serde_json::Value>,
    pub host_command: Option<String>,
}

impl SessionSwitches {
    pub fn cli() -> Self {
        SessionSwitches {
            project_instructions: true,
            background_job_notifications: true,
            session_start_date: true,
            configured_mcp: true,
            defer_mcp_tools: true,
            model_tiers: None,
            host_command: Some(invoked_command(
                std::env::var_os(INVOKED_COMMAND_ENV),
                std::env::args_os().next().as_deref(),
            )),
        }
    }
}

pub const MCP_RECONNECT_COMMAND: &str = "/mcp reconnect";

pub const MCP_WAIT_POLL: std::time::Duration = std::time::Duration::from_millis(50);

pub use super::lean_wait::LEAN_WAIT_POLL;
pub use super::lean_wait::constraints_enforce_project_rules;
pub use super::lean_wait::has_active_project_rules;
pub use super::lean_wait::lean_install_dir_active;
pub use super::lean_wait::lean_wait_active;

fn detect_prefix_dir() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?.canonicalize().ok()?;
    let bin_dir = exe.parent()?;
    Some(bin_dir.parent()?.to_path_buf())
}

fn spawn_lean_wait_watcher(
    done: Arc<AtomicBool>,
    prefix_dir: Option<PathBuf>,
    state_dir: PathBuf,
    rules: super::lean_wait::RulesPlace,
    bridge: Arc<Bridge>,
) -> Option<JoinHandle<()>> {
    std::thread::Builder::new()
        .name("lean-wait-watch".into())
        .spawn(move || {
            let mut shown = false;
            while !done.load(Ordering::SeqCst) && !bridge.aborting.load(Ordering::SeqCst) {
                let active = lean_wait_active(prefix_dir.as_deref(), &state_dir, &rules.lookup());
                if active && !shown {
                    shown = true;
                    (bridge.sink)(KernelMsg::LeanWait(true));
                } else if !active && shown {
                    shown = false;
                    (bridge.sink)(KernelMsg::LeanWait(false));
                }
                std::thread::sleep(LEAN_WAIT_POLL);
            }
            if shown {
                (bridge.sink)(KernelMsg::LeanWait(false));
            }
        })
        .ok()
}

pub fn mcp_settled(describe: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(describe)
        .map(|v| v["configured"]["state"].as_str() != Some("connecting"))
        .unwrap_or(true)
}

type McpDescribe = unsafe extern "C" fn(
    *mut raw::metask_agentcore_runtime,
    *mut raw::metask_agentcore_owned_bytes_v1,
    *mut raw::metask_agentcore_owned_bytes_v1,
) -> u32;

fn mcp_settled_now(
    api: &sys::Api,
    runtime: *mut raw::metask_agentcore_runtime,
    describe: McpDescribe,
) -> bool {
    let mut out = api.owned_buffer();
    let mut error = api.owned_buffer();
    let status = unsafe { describe(runtime, out.as_mut_ptr(), error.as_mut_ptr()) };
    status != raw::METASK_AGENTCORE_STATUS_OK || mcp_settled(&buffer_text(&out))
}

fn wait_for_mcp(
    api: &sys::Api,
    runtime: *mut raw::metask_agentcore_runtime,
    describe: McpDescribe,
    bridge: &Bridge,
) -> bool {
    if mcp_settled_now(api, runtime, describe) {
        return !bridge.aborting.load(Ordering::SeqCst);
    }
    (bridge.sink)(KernelMsg::McpWait(true));
    while !bridge.aborting.load(Ordering::SeqCst) && !mcp_settled_now(api, runtime, describe) {
        std::thread::sleep(MCP_WAIT_POLL);
    }
    (bridge.sink)(KernelMsg::McpWait(false));
    !bridge.aborting.load(Ordering::SeqCst)
}

pub fn follow_mcp_request(root: &str, additional_directories: &[String]) -> String {
    serde_json::json!({
        "workspace_root": root,
        "cwd": root,
        "mode": "auto",
        "additional_directories": additional_directories,
        "reconnect_command": MCP_RECONNECT_COMMAND,
    })
    .to_string()
}

pub const DEFAULT_COMMAND: &str = "metacodes";

pub use super::INVOKED_COMMAND_ENV;
pub use super::is_command_name;

pub fn invoked_command(
    handed_over: Option<std::ffi::OsString>,
    argv0: Option<&std::ffi::OsStr>,
) -> String {
    handed_over
        .and_then(|name| name.into_string().ok())
        .filter(|name| is_command_name(name))
        .unwrap_or_else(|| command_name_of(argv0))
}

pub fn command_name_of(argv0: Option<&std::ffi::OsStr>) -> String {
    let named = argv0
        .and_then(|path| std::path::Path::new(path).file_name())
        .and_then(|name| name.to_str())
        .map(|name| {
            if cfg!(windows) {
                for extension in [".exe", ".cmd"] {
                    if name.len() > extension.len()
                        && name.is_char_boundary(name.len() - extension.len())
                        && name[name.len() - extension.len()..].eq_ignore_ascii_case(extension)
                    {
                        return &name[..name.len() - extension.len()];
                    }
                }
            }
            name
        })
        .filter(|name| is_command_name(name));
    named.unwrap_or(DEFAULT_COMMAND).to_string()
}

pub fn run_policy_request(
    budget: Option<f64>,
    overrides: &super::RequestOverrides,
) -> Option<String> {
    policy_request(budget, overrides, &SessionSwitches::default())
}

pub fn policy_request(
    budget: Option<f64>,
    overrides: &super::RequestOverrides,
    switches: &SessionSwitches,
) -> Option<String> {
    let mut request = serde_json::Map::new();
    for (name, on) in [
        ("project_instructions", switches.project_instructions),
        (
            "background_job_notifications",
            switches.background_job_notifications,
        ),
        ("session_start_date", switches.session_start_date),
        ("configured_mcp", switches.configured_mcp),
        ("defer_mcp_tools", switches.defer_mcp_tools),
    ] {
        if on {
            request.insert(name.into(), serde_json::Value::Bool(true));
        }
    }
    if let Some(tiers) = &switches.model_tiers {
        request.insert("model_tiers".into(), tiers.clone());
    }
    if let Some(command) = switches.host_command.as_ref().filter(|c| !c.is_empty()) {
        request.insert("host_command".into(), serde_json::json!(command));
    }
    if let Some(budget) = budget {
        request.insert("cost_budget_usd".into(), serde_json::json!(budget));
    }
    if !overrides.is_empty() {
        request.insert(
            "request_overrides".into(),
            serde_json::json!({
                "temperature": overrides.temperature,
                "top_p": overrides.top_p,
                "max_tokens": overrides.max_tokens,
            }),
        );
    }
    (!request.is_empty()).then(|| serde_json::Value::Object(request).to_string())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Provider {
    Anthropic,
    OpenAi,
}

impl Provider {
    pub fn parse(name: &str) -> Option<Self> {
        match name {
            "anthropic" => Some(Provider::Anthropic),
            "openai" => Some(Provider::OpenAi),
            _ => None,
        }
    }

    fn code(self) -> u32 {
        match self {
            Provider::Anthropic => raw::METASK_AGENTCORE_PROVIDER_ANTHROPIC,
            Provider::OpenAi => raw::METASK_AGENTCORE_PROVIDER_OPENAI,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShellPolicy {
    Disabled,
    Sandboxed,
    Unrestricted,
}

impl ShellPolicy {
    fn code(self) -> u32 {
        match self {
            ShellPolicy::Disabled => raw::METASK_AGENTCORE_SHELL_DISABLED,
            ShellPolicy::Sandboxed => raw::METASK_AGENTCORE_SHELL_SANDBOXED,
            ShellPolicy::Unrestricted => raw::METASK_AGENTCORE_SHELL_UNRESTRICTED,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct LaunchBlueprint {
    pub cli_permission_mode: Option<String>,
    pub cli_permissions: crate::app::settings::CliPermissions,
    pub cli_flags: crate::route::start::Flags,
    pub cli_add_dirs: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct RealConfig {
    pub state_dir: PathBuf,
    pub sessions_dir: Option<PathBuf>,
    pub workspace_root: PathBuf,
    pub provider: Provider,
    pub base_url: String,
    pub api_key: crate::route::Secret,
    pub model: String,
    pub permission_mode: String,
    pub bypass_disabled: bool,
    pub auto_disabled: bool,
    pub startup_notices: Vec<String>,
    pub shell: ShellPolicy,
    pub builtin_tools: Vec<String>,
    pub allowed_tools: Vec<String>,
    pub persist_transcript: bool,
    pub resume_session_id: Option<String>,
    pub resume_include_archived: bool,
    pub resume_latest: bool,
    pub announce_resume: bool,
    pub open_resume_picker: bool,
    pub view_when_held: bool,
    pub pick_when_refused: bool,
    pub new_session_id: Option<String>,
    pub max_turns: u32,
    pub cost_budget_usd: Option<f64>,
    pub request_overrides: super::RequestOverrides,
    pub permission_rules: super::PermissionRules,
    pub model_prices: Vec<crate::app::pricing::ModelPrice>,
    pub preview: u64,
    pub startup: Option<crate::route::start::StartInput>,
    pub route: Option<crate::route::Route>,
    pub additional_dirs: Vec<String>,
    pub switches: SessionSwitches,
    pub full_tools: bool,
    pub progress_updates: bool,
    pub stall_gate: StallGate,
    pub kernel_log: KernelLog,
    pub kg_service: Option<PathBuf>,
    pub install_layout: bool,
    pub workspace_home: Option<PathBuf>,
    pub launch: LaunchBlueprint,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum KernelLog {
    #[default]
    Suppressed,
    Stderr,
    Verbose,
}

impl RealConfig {
    pub fn new(
        state_dir: PathBuf,
        workspace_root: PathBuf,
        base_url: String,
        model: String,
    ) -> Self {
        let tools: Vec<String> = DEFAULT_TOOLS.iter().map(|t| t.to_string()).collect();
        RealConfig {
            state_dir,
            sessions_dir: None,
            workspace_root,
            provider: Provider::Anthropic,
            base_url,
            api_key: crate::route::Secret::default(),
            model,
            permission_mode: "default".into(),
            bypass_disabled: false,
            auto_disabled: false,
            startup_notices: Vec::new(),
            shell: ShellPolicy::Unrestricted,
            builtin_tools: tools.clone(),
            allowed_tools: tools,
            persist_transcript: true,
            resume_session_id: None,
            resume_include_archived: false,
            resume_latest: false,
            announce_resume: false,
            open_resume_picker: false,
            view_when_held: false,
            pick_when_refused: false,
            new_session_id: None,
            max_turns: DEFAULT_MAX_TURNS,
            cost_budget_usd: None,
            request_overrides: super::RequestOverrides::default(),
            permission_rules: super::PermissionRules::default(),
            model_prices: Vec::new(),
            preview: 0,
            startup: None,
            route: None,
            additional_dirs: Vec::new(),
            switches: SessionSwitches::default(),
            full_tools: false,
            progress_updates: false,
            stall_gate: StallGate::HostDefault,
            kernel_log: KernelLog::Suppressed,
            kg_service: None,
            install_layout: false,
            workspace_home: super::home_dir(),
            launch: LaunchBlueprint::default(),
        }
    }

    pub fn home_text(&self) -> String {
        self.workspace_home
            .as_ref()
            .map(|h| h.display().to_string())
            .unwrap_or_default()
    }

    pub fn cli_session(&mut self) {
        self.full_tools = true;
        self.switches = SessionSwitches::cli();
        self.progress_updates = true;
    }

    pub fn builtins(&self) -> Vec<String> {
        if self.full_tools {
            cli_tools(self.preview)
        } else {
            self.builtin_tools.clone()
        }
    }

    pub fn selected(&self) -> Vec<String> {
        if self.full_tools {
            cli_tools(self.preview)
        } else {
            self.allowed_tools.clone()
        }
    }

    pub fn startup(
        state_dir: PathBuf,
        workspace_root: PathBuf,
        input: crate::route::start::StartInput,
    ) -> Self {
        let mut config = RealConfig::new(state_dir, workspace_root, String::new(), String::new());
        config.max_turns = max_turns_from(input.env.non_empty("METACODES_MAX_TURNS"));
        config.cost_budget_usd = cost_budget_from(input.env.non_empty("METACODES_COST_BUDGET"));
        config.startup = Some(input);
        config.cli_session();
        config
    }
}

const UNBOUND_MODEL: &str = "unbound";
pub const UNBOUND_BASE_URL: &str = "http://127.0.0.1:9/";
pub const UNBOUND_KEY: &str = "metacodes-tui-local";
pub const UNBOUND_REFUSAL: &str = "No model is set up: /login, or configure .env";
pub const MODEL_UNCHOSEN_REFUSAL: &str =
    "No model is set up: the Metask sign-in has no model chosen yet; /model chooses one";

pub fn session_base_url<'a>(route_base: Option<&'a str>, configured: &'a str) -> &'a str {
    match route_base {
        Some(base) => base,
        None if configured.is_empty() => UNBOUND_BASE_URL,
        None => configured,
    }
}
pub const OFFERS_REFRESH: &str = r#"{"refresh":true}"#;

pub const DEFAULT_TOOLS: [&str; 10] = [
    "Read",
    "Write",
    "Edit",
    "Glob",
    "Grep",
    "Bash",
    "BashOutput",
    "KillShell",
    "WebFetch",
    "AskUserQuestion",
];

pub const CLI_TOOLS: [&str; 38] = [
    "Read",
    "Write",
    "Edit",
    "ApplyPatch",
    "Glob",
    "Grep",
    "CodeMap",
    "FindSymbol",
    "Bash",
    "BashOutput",
    "KillShell",
    "Monitor",
    "NotebookEdit",
    "EnterWorktree",
    "ExitWorktree",
    "ListMcpResourcesTool",
    "ReadMcpResourceTool",
    "PushNotification",
    "WebFetch",
    "WebSearch",
    "AskUserQuestion",
    "KgRemember",
    "KgRecall",
    "KgContext",
    "FormalAuditTask",
    "TaskCreate",
    "TaskGet",
    "TaskList",
    "TaskUpdate",
    "TaskStop",
    "TaskOutput",
    "Task",
    "TaskBatch",
    "Agent",
    "ToolSearch",
    "CallTool",
    "ScheduleWakeup",
    "CronCreate",
];

pub const CRON_TOOLS: [&str; 4] = ["CronCreate", "CronDelete", "CronList", "ScheduleWakeup"];

pub fn cli_tools(preview: u64) -> Vec<String> {
    let mut tools: Vec<String> = CLI_TOOLS.iter().map(|t| t.to_string()).collect();
    for cron in CRON_TOOLS {
        if !tools.iter().any(|t| t == cron) {
            tools.push(cron.to_string());
        }
    }
    if preview & crate::app::preview::EXECUTE_CODE != 0 {
        tools.push("ExecuteCode".to_string());
    }
    tools
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KernelError {
    pub status: u32,
    pub detail: String,
}

impl std::fmt::Display for KernelError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.detail.is_empty() {
            write!(f, "{}", status_name(self.status))
        } else {
            write!(f, "{}: {}", status_name(self.status), self.detail)
        }
    }
}

pub fn status_name(status: u32) -> String {
    let name = match status {
        raw::METASK_AGENTCORE_STATUS_OK => "Ok",
        raw::METASK_AGENTCORE_STATUS_INVALID_ARGUMENT => "InvalidArgument",
        raw::METASK_AGENTCORE_STATUS_OUT_OF_MEMORY => "OutOfMemory",
        raw::METASK_AGENTCORE_STATUS_BUSY => "Busy",
        raw::METASK_AGENTCORE_STATUS_STALE_RUN => "StaleRun",
        raw::METASK_AGENTCORE_STATUS_TOO_LATE => "TooLate",
        raw::METASK_AGENTCORE_STATUS_INVALID_STATE => "InvalidState",
        raw::METASK_AGENTCORE_STATUS_CORE_ERROR => "CoreError",
        raw::METASK_AGENTCORE_STATUS_CALLBACK_FAILED => "CallbackFailed",
        raw::METASK_AGENTCORE_STATUS_INTERNAL_ERROR => "InternalError",
        raw::METASK_AGENTCORE_STATUS_RESOURCE_LIMIT => "ResourceLimit",
        raw::METASK_AGENTCORE_STATUS_GOAL_CONFLICT => "GoalConflict",
        raw::METASK_AGENTCORE_STATUS_MESSAGE_POSITION_OUT_OF_RANGE => "PositionOutOfRange",
        raw::METASK_AGENTCORE_STATUS_NOT_USER_MESSAGE => "NotUserMessage",
        raw::METASK_AGENTCORE_STATUS_MESSAGE_POSITION_COMPACTED => "PositionCompacted",
        raw::METASK_AGENTCORE_STATUS_CHECKPOINT_BUDGET_REQUIRED => "CheckpointBudgetRequired",
        raw::METASK_AGENTCORE_STATUS_LOGICAL_SESSION_CONFLICT => "LogicalSessionConflict",
        raw::METASK_AGENTCORE_STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED => "UnsupportedTranscriptFormat",
        super::share::STATUS_HANDOFF_IN_PROGRESS => "SessionHandoffInProgress",
        other => return format!("Status{other}"),
    };
    name.to_string()
}

fn unsaved_save(
    failed_what: &str,
    written_what: &str,
    failed_tail: &str,
    outcome: u32,
    error: u32,
) -> Option<String> {
    let (what, tail) = match outcome {
        raw::METASK_AGENTCORE_TRANSCRIPT_OUTCOME_FAILED => (failed_what, failed_tail),
        raw::METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN
            if error != raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_NONE =>
        {
            (written_what, "")
        }
        _ => return None,
    };
    let reason = match error {
        raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_PERMISSION_DENIED => "permission denied",
        raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_PATH_NOT_FOUND => "the session's directory is gone",
        raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_PATH_TOO_LONG => "the path is too long",
        raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_LOCK_BUSY => "the session's files are in use",
        raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_OUT_OF_MEMORY => "out of memory",
        raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_UNSUPPORTED_FORMAT => {
            "a newer version wrote the session's files"
        }
        _ => return Some(format!("{what}. The disk may be full.{tail}")),
    };
    Some(format!("{what}: {reason}.{tail}"))
}

fn unsaved_turn(outcome: u32, error: u32) -> Option<String> {
    unsaved_save(
        "This turn was not saved in the session",
        "This turn is saved in the session. The session's title and other details are not up to date yet",
        "",
        outcome,
        error,
    )
}

fn unsaved_compaction(outcome: u32, error: u32) -> Option<String> {
    unsaved_save(
        "The compaction was not saved in the session",
        "The compaction is saved in the session. The session's title and other details are not up to date yet",
        " metacodes will try again with the next save.",
        outcome,
        error,
    )
}

fn note_save_outcome(unsaved_save: &AtomicBool, outcome: u32, error: u32) {
    match outcome {
        raw::METASK_AGENTCORE_TRANSCRIPT_OUTCOME_FAILED => {
            unsaved_save.store(true, Ordering::SeqCst);
        }
        raw::METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN
            if error != raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_NONE =>
        {
            unsaved_save.store(true, Ordering::SeqCst);
        }
        raw::METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN => {
            unsaved_save.store(false, Ordering::SeqCst);
        }
        _ => {}
    }
}

fn stop_reason(code: u32) -> StopReason {
    match code {
        raw::METASK_AGENTCORE_STOP_MAX_TURNS => StopReason::MaxTurns,
        raw::METASK_AGENTCORE_STOP_ABORTED => StopReason::Aborted,
        raw::METASK_AGENTCORE_STOP_TOOL_ERROR => StopReason::ToolError,
        raw::METASK_AGENTCORE_STOP_API_ERROR => StopReason::ApiError,
        raw::METASK_AGENTCORE_STOP_TOOL_LOOP => StopReason::ToolLoop,
        raw::METASK_AGENTCORE_STOP_CHECKPOINT_BUDGET_EXHAUSTED => {
            StopReason::CheckpointBudgetExhausted
        }
        raw::METASK_AGENTCORE_STOP_CHECKPOINT_RESOURCE_LIMIT => StopReason::CheckpointResourceLimit,
        raw::METASK_AGENTCORE_STOP_BUDGET => StopReason::Budget,
        raw::METASK_AGENTCORE_STOP_BACKGROUNDED => StopReason::Backgrounded,
        _ => StopReason::EndTurn,
    }
}

#[derive(Clone, Copy)]
struct Shared<T>(T);

unsafe impl<T> Send for Shared<T> {}
unsafe impl<T> Sync for Shared<T> {}

struct Bridge {
    sink: KernelSink,
    pending: Mutex<Option<mpsc::Sender<UiResponse>>>,
    session_id: Mutex<Option<String>>,
    aborting: AtomicBool,
    abandoned: Mutex<AbandonedNotice>,
    root_run: AtomicU64,
    moved_run: AtomicU64,
    unsaved_save: AtomicBool,
    queued_input: AtomicBool,
}

impl Bridge {
    fn note_abandoned(&self, describe: &str) {
        let fresh = self
            .abandoned
            .lock()
            .ok()
            .and_then(|mut seen| seen.take_new(describe));
        if let Some(notice) = fresh {
            (self.sink)(KernelMsg::Warning(notice));
        }
    }

    fn note_run(&self, run: *const raw::metask_agentcore_run_context_v1) {
        if run.is_null() {
            return;
        }
        let view = unsafe { (*run).session_id };
        if let Ok(bytes) = unsafe { sys::borrowed_bytes(view) }
            && !bytes.is_empty()
            && let Ok(mut slot) = self.session_id.lock()
        {
            *slot = Some(String::from_utf8_lossy(bytes).into_owned());
        }
    }

    fn note_notification(&self, run: *const raw::metask_agentcore_run_context_v1) {
        if run.is_null() {
            return;
        }
        let run_id = unsafe { (*run).run_id };
        if run_id != 0 && run_id == self.root_run.load(Ordering::SeqCst) {
            self.moved_run.store(run_id, Ordering::SeqCst);
        }
    }

    fn end_root_run(&self, run_id: u64) {
        let _ = self
            .root_run
            .compare_exchange(run_id, 0, Ordering::SeqCst, Ordering::SeqCst);
    }

    fn cancel_pending(&self) {
        if let Ok(mut slot) = self.pending.lock() {
            slot.take();
        }
    }
}

pub const STUCK_TOOL_ENV: &str = "METACODES_TUI_TEST_STUCK_TOOL";

fn holds_the_run(event: &CoreEvent) -> bool {
    static STUCK: OnceLock<Option<String>> = OnceLock::new();
    let CoreEvent::ToolStart(start) = event else {
        return false;
    };
    STUCK
        .get_or_init(|| {
            std::env::var(STUCK_TOOL_ENV)
                .ok()
                .filter(|name| !name.is_empty())
        })
        .as_deref()
        == Some(start.name.as_str())
}

unsafe extern "C" fn on_event(
    ctx: *mut c_void,
    run: *const raw::metask_agentcore_run_context_v1,
    json: raw::metask_agentcore_bytes_view_v1,
) -> u32 {
    let result = crate::term::catch_quietly(|| {
        let bridge = unsafe { &*(ctx as *const Bridge) };
        bridge.note_run(run);
        let Ok(bytes) = (unsafe { sys::borrowed_bytes(json) }) else {
            return;
        };
        let Ok(text) = std::str::from_utf8(bytes) else {
            return;
        };
        if let Ok(event) = CoreEvent::decode(text) {
            if matches!(event, CoreEvent::Notification(_)) {
                bridge.note_notification(run);
            }
            let held = holds_the_run(&event);
            (bridge.sink)(KernelMsg::Event(event));
            if held {
                loop {
                    std::thread::park();
                }
            }
        }
    });
    match result {
        Ok(()) => raw::METASK_AGENTCORE_EVENT_CONTINUE,
        Err(_) => raw::METASK_AGENTCORE_EVENT_FATAL,
    }
}

unsafe extern "C" fn on_ui_request(
    ctx: *mut c_void,
    run: *const raw::metask_agentcore_run_context_v1,
    json: raw::metask_agentcore_bytes_view_v1,
    out: *mut raw::metask_agentcore_owned_bytes_v1,
) -> u32 {
    let result = crate::term::catch_quietly(|| {
        let bridge = unsafe { &*(ctx as *const Bridge) };
        bridge.note_run(run);
        let Ok(bytes) = (unsafe { sys::borrowed_bytes(json) }) else {
            return raw::METASK_AGENTCORE_UI_UNAVAILABLE;
        };
        let Ok(request) = std::str::from_utf8(bytes)
            .map_err(|e| e.to_string())
            .and_then(UiRequest::decode)
        else {
            return raw::METASK_AGENTCORE_UI_UNAVAILABLE;
        };
        let (tx, rx) = mpsc::channel();
        match bridge.pending.lock() {
            Ok(_) if bridge.aborting.load(Ordering::SeqCst) => {
                return raw::METASK_AGENTCORE_UI_CANCELLED;
            }
            Ok(mut slot) => *slot = Some(tx),
            Err(_) => return raw::METASK_AGENTCORE_UI_UNAVAILABLE,
        }
        let permission = match &request {
            UiRequest::Permission(permission) => Some(permission.clone()),
            UiRequest::AskQuestion(_) => None,
        };
        (bridge.sink)(KernelMsg::UiRequest(request));
        let Ok(response) = rx.recv() else {
            return raw::METASK_AGENTCORE_UI_CANCELLED;
        };
        let response = match permission {
            Some(permission) => permission.widen(response),
            None => response,
        };
        match response.encode() {
            Some(body) => {
                unsafe { *out = sys::host_bytes_from_vec(body.into_bytes()) };
                raw::METASK_AGENTCORE_UI_ANSWERED
            }
            None => raw::METASK_AGENTCORE_UI_UNAVAILABLE,
        }
    });
    result.unwrap_or(raw::METASK_AGENTCORE_UI_FATAL)
}

unsafe extern "C" fn release_response(
    _: *mut c_void,
    bytes: *mut raw::metask_agentcore_owned_bytes_v1,
) {
    if bytes.is_null() {
        return;
    }
    let _ = crate::term::catch_quietly(|| unsafe {
        let _ = sys::release_host_bytes(&mut *bytes);
    });
}

unsafe extern "C" fn on_pending_input(
    ctx: *mut c_void,
    _: *const raw::metask_agentcore_run_context_v1,
) -> u32 {
    if ctx.is_null() {
        return 0;
    }
    crate::term::catch_quietly(|| {
        let bridge = unsafe { &*(ctx as *const Bridge) };
        u32::from(bridge.queued_input.load(Ordering::Acquire))
    })
    .unwrap_or(0)
}

fn view(text: &str) -> raw::metask_agentcore_bytes_view_v1 {
    sys::bytes_view(text.as_bytes())
}

fn buffer_text(buffer: &sys::OwnedBuffer) -> String {
    buffer
        .as_bytes()
        .map(|b| String::from_utf8_lossy(b).into_owned())
        .unwrap_or_default()
}

fn check(status: u32, diagnostic: &sys::OwnedBuffer) -> Result<(), KernelError> {
    if status == raw::METASK_AGENTCORE_STATUS_OK {
        Ok(())
    } else {
        Err(KernelError {
            status,
            detail: buffer_text(diagnostic),
        })
    }
}

fn answered(
    status: u32,
    out: &sys::OwnedBuffer,
    error: &sys::OwnedBuffer,
) -> Result<String, KernelError> {
    let json = buffer_text(out);
    match check(status, error) {
        Ok(()) => Ok(json),
        Err(err) => Err(KernelError {
            status: err.status,
            detail: super::share::refusal_detail(&json, err.detail),
        }),
    }
}

fn explain_query(err: KernelError) -> KernelError {
    let told = err.to_string();
    match crate::app::load_failure::denied(&told) {
        Some(_) => KernelError {
            status: err.status,
            detail: format!(
                "error: --resume: {}",
                crate::app::load_failure::in_words(&told)
            ),
        },
        None => err,
    }
}

struct RuntimeHandle {
    api: sys::Api,
    raw: *mut raw::metask_agentcore_runtime,
    leak: bool,
}

impl Drop for RuntimeHandle {
    fn drop(&mut self) {
        if self.leak {
            return;
        }
        let mut diagnostic = self.api.owned_buffer();
        if let Some(destroy) = self.api.runtime().destroy() {
            unsafe { destroy(self.raw, diagnostic.as_mut_ptr()) };
        }
    }
}

struct Worker {
    handle: JoinHandle<()>,
    run_id: u64,
}

const COMPACT_ABORT_RETRY: std::time::Duration = std::time::Duration::from_millis(1);
const SHELL_ABORT_RETRY: std::time::Duration = std::time::Duration::from_millis(1);

struct Compaction {
    id: u64,
    handle: JoinHandle<bool>,
}

struct ShellRun {
    id: u64,
    handle: JoinHandle<bool>,
}

fn compact_report(
    result: &raw::metask_agentcore_compact_result_v1,
    messages: u64,
    reason: String,
) -> super::CompactReport {
    use super::CompactOutcome;
    super::CompactReport {
        outcome: match result.outcome_code {
            raw::METASK_AGENTCORE_COMPACT_COMPACTED => CompactOutcome::Compacted,
            raw::METASK_AGENTCORE_COMPACT_DEGRADED => CompactOutcome::Degraded,
            raw::METASK_AGENTCORE_COMPACT_ABORTED => CompactOutcome::Aborted,
            _ => CompactOutcome::NoChange,
        },
        before_tokens: result.before_context_tokens,
        after_tokens: result.after_context_tokens,
        messages,
        window_tokens: result.window_tokens,
        threshold: result.manual_compact_threshold,
        reason,
    }
}

struct OnceRoute {
    previous: crate::route::Route,
    used: bool,
}

#[derive(Default)]
struct AllSessionsListState {
    busy: bool,
    pending: Option<(u64, super::SessionListQuery)>,
}

pub struct RealKernel {
    api: sys::Api,
    config: RealConfig,
    host_sink: KernelSink,
    muted: Arc<AtomicBool>,
    bridge: Arc<Bridge>,
    session: *mut raw::metask_agentcore_session,
    runtime: RuntimeHandle,
    running: Arc<AtomicBool>,
    next_run: u64,
    next_input: AtomicU64,
    worker: Option<Worker>,
    persisted: bool,
    goal_cleared: bool,
    journal: RunJournal,
    reopen: Reopen,
    last_constraints: Option<String>,
    login: *mut raw::metask_agentcore_login,
    skill_query: Option<String>,
    rebound_skills: Option<Result<String, String>>,
    interview: Option<JoinHandle<()>>,
    compaction: Option<Compaction>,
    shell: Option<ShellRun>,
    once: Option<OnceRoute>,
    notices: Vec<String>,
    failure_route: Option<crate::app::next_step::Route>,
    refresher: Option<(super::OffersAsk, JoinHandle<()>)>,
    offers_asked: u64,
    listing: Option<JoinHandle<()>>,
    all_sessions_worker: Option<JoinHandle<()>>,
    all_sessions_state: Arc<Mutex<AllSessionsListState>>,
    binding: Option<Binding>,
    hooks: Option<Result<String, String>>,
    mcp_connected: bool,
    alerts: Vec<String>,
    start_input: Option<crate::route::start::StartInput>,
    problems: super::ConfigProblems,
    announced_resume_label: Option<String>,
    failed_start: Option<FailedStart>,
    host: sharing::Host,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum MetaskOffersAuth {
    Session,
    Key {
        api_key: crate::route::Secret,
        base_url: Option<String>,
    },
}

struct Binding {
    credentials: crate::route::credentials::Credentials,
    file_key_counts: bool,
    metask_key_requested: bool,
    unbound: Option<String>,
    started_without_metask_sign_in: bool,
    first_start: bool,
    model_choice_pending: bool,
    notices: Vec<String>,
    endpoint_override: Option<(String, String)>,
    preset: Option<String>,
    start_model_source: Option<crate::route::start::StartModelSource>,
}

impl RealKernel {
    pub fn start(config: RealConfig, sink: KernelSink) -> Result<Self, KernelError> {
        let api = sys::Api::discover().map_err(|e| KernelError {
            status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
            detail: format!("{e:?}"),
        })?;
        let runtime = create_runtime(api, &config)?;
        let host_sink = sink;
        let muted = Arc::new(AtomicBool::new(false));
        let sink: KernelSink = {
            let (host_sink, muted) = (host_sink.clone(), muted.clone());
            Arc::new(move |msg| {
                if !muted.load(Ordering::Acquire) {
                    host_sink(msg);
                }
            })
        };
        let bridge = Arc::new(Bridge {
            sink,
            pending: Mutex::new(None),
            session_id: Mutex::new(None),
            aborting: AtomicBool::new(false),
            abandoned: Mutex::new(AbandonedNotice::default()),
            root_run: AtomicU64::new(0),
            moved_run: AtomicU64::new(0),
            unsaved_save: AtomicBool::new(false),
            queued_input: AtomicBool::new(false),
        });
        let mut kernel = RealKernel {
            api,
            config,
            host_sink,
            muted,
            bridge,
            session: ptr::null_mut(),
            runtime,
            running: Arc::new(AtomicBool::new(false)),
            next_run: 1,
            next_input: AtomicU64::new(1),
            worker: None,
            persisted: false,
            goal_cleared: false,
            journal: RunJournal::Ephemeral,
            reopen: Reopen::Settled,
            last_constraints: None,
            login: ptr::null_mut(),
            skill_query: None,
            rebound_skills: None,
            interview: None,
            compaction: None,
            shell: None,
            once: None,
            notices: Vec::new(),
            failure_route: None,
            refresher: None,
            offers_asked: 0,
            listing: None,
            all_sessions_worker: None,
            all_sessions_state: Arc::new(Mutex::new(AllSessionsListState::default())),
            binding: None,
            hooks: None,
            mcp_connected: false,
            alerts: Vec::new(),
            problems: super::ConfigProblems::default(),
            start_input: None,
            announced_resume_label: None,
            failed_start: None,
            host: sharing::Host::default(),
        };
        let resolved = if kernel.config.resume_latest {
            Some(
                kernel
                    .resolve_session("", true, false)
                    .map_err(explain_query)?,
            )
        } else if let Some(query) = kernel.config.resume_session_id.take() {
            match kernel
                .resolve_session(&query, false, kernel.config.resume_include_archived)
                .map_err(explain_query)
            {
                Ok(entry) => Some(entry),
                Err(mut err) => {
                    let missing_here = !err.detail.contains("multiple sessions")
                        && !err.detail.contains("ambiguous")
                        && (err.detail.contains("no session")
                            || err.detail.contains("no saved sessions")
                            || err.detail.contains("no_matching_session")
                            || err.detail.contains("no_sessions"));
                    if missing_here && let Some(hint) = kernel.hint_other_folder_matches(&query) {
                        err.detail = hint;
                    }
                    if kernel.config.pick_when_refused {
                        kernel.failed_start = Some(FailedStart::Unresolved {
                            query,
                            detail: if err.detail.is_empty() {
                                err.to_string()
                            } else {
                                err.detail
                            },
                        });
                        None
                    } else {
                        return Err(err);
                    }
                }
            }
        } else {
            None
        };
        let mut resume_label = None;
        if let Some(entry) = resolved
            .as_ref()
            .filter(|_| kernel.config.view_when_held && kernel.can_share())
        {
            let target = super::OpenTarget {
                id: entry.session_id.clone(),
                line: format!("/resume {}", crate::app::sessions::title(entry)),
                title: crate::app::sessions::session_title(entry),
                untitled: entry.untitled(),
            };
            kernel.defer_opening(target);
        }
        if let Some(entry) = resolved {
            let label = if !entry.display_label.is_empty() {
                entry.display_label
            } else {
                entry.title
            };
            if kernel.config.resume_latest || kernel.config.announce_resume {
                kernel.announced_resume_label = Some(label.clone());
            }
            resume_label = Some(label);
            kernel.config.resume_session_id = Some(entry.session_id);
        }
        if let Some(input) = kernel.config.startup.take() {
            kernel.start_input = Some(input.clone());
            let model_pinned = input.flags.model.is_some();
            let chosen =
                crate::route::start::choose(input, &mut kernel).map_err(|detail| KernelError {
                    status: raw::METASK_AGENTCORE_STATUS_INVALID_ARGUMENT,
                    detail,
                })?;
            let unbound = chosen.reminder_text();
            let first_start = chosen.unbound == Some(crate::route::Unbound::NothingConfigured)
                && chosen.reminder.unchosen_local.is_empty();
            let started_without_metask_sign_in = matches!(
                chosen.unbound,
                Some(crate::route::Unbound::MissingCredential { metask: true, .. })
            );
            let model_choice_pending = !model_pinned
                && matches!(
                    chosen.unbound,
                    Some(crate::route::Unbound::MetaskModelUnchosen)
                );
            kernel.config.route = chosen.route;
            kernel.binding = Some(Binding {
                credentials: chosen.credentials,
                file_key_counts: chosen.file_key_counts,
                metask_key_requested: chosen.metask_key_requested,
                unbound,
                started_without_metask_sign_in,
                first_start,
                model_choice_pending,
                notices: chosen.notices,
                endpoint_override: chosen.endpoint_override,
                preset: chosen.preset,
                start_model_source: chosen.start_model_source,
            });
        }
        let mut resume = kernel.config.resume_session_id.clone();
        kernel.persisted = resume.is_some();
        let fresh = kernel.config.new_session_id.clone();
        kernel.connect_mcp();
        if kernel.config.resume_session_id.is_none() {
            kernel.backfill_folder_record();
        }
        if kernel.deferred().is_some() {
            kernel.config.resume_session_id = None;
            *kernel.bridge.session_id.lock().unwrap() = resume;
            kernel.startup_alerts();
            kernel.note_failure_route();
            return Ok(kernel);
        }
        let created = kernel.create_session(resume.as_deref(), fresh.as_deref());
        let created = created.map_err(|err| match &resume {
            Some(id) => kernel.explain_refusal(id, err),
            None => err,
        });
        let refused = match (&created, &resume, &resume_label) {
            (Err(err), Some(id), Some(label)) if kernel.config.pick_when_refused => {
                Some(FailedStart::NotOpened {
                    id: id.clone(),
                    label: label.clone(),
                    detail: err.detail.clone(),
                    status_line: err.to_string(),
                })
            }
            _ => None,
        };
        let replaced =
            refused.and_then(|failed| Some((failed, kernel.create_session(None, None).ok()?)));
        let created = match replaced {
            Some((failed, empty)) => {
                kernel.failed_start = Some(failed);
                kernel.persisted = false;
                kernel.config.resume_session_id = None;
                resume = None;
                Ok(empty)
            }
            None => created,
        };
        (kernel.session, kernel.journal) = created.map_err(|err| match &resume_label {
            Some(label) => KernelError {
                status: err.status,
                detail: crate::app::sessions::resume_failure(label, &err.detail, &err.to_string()),
            },
            None => err,
        })?;
        kernel.reopen = Reopen::for_journal(kernel.journal);
        if resume.is_some() {
            kernel.hold_anchor();
        }
        if let Some(id) = resume.or(fresh) {
            *kernel.bridge.session_id.lock().unwrap() = Some(id);
        }
        kernel.prepare_session()?;
        kernel.backfill_folder_record();
        kernel.note_abandoned();
        kernel.startup_alerts();
        kernel.note_failure_route();
        Ok(kernel)
    }

    fn backfill_folder_record(&self) {
        if self.failed_start.is_some() {
            return;
        }
        let Some(project_dir) = self.library().project_directory() else {
            return;
        };
        if !project_dir.is_dir() {
            return;
        }
        let raw = self.config.workspace_root.display().to_string();
        let Some(canonical) = super::lean_wait::canonical_session_cwd(&raw) else {
            return;
        };
        let expected_hash = super::lean_wait::cwd_hash_hex(&canonical);
        let matches_dir = project_dir
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|name| name == expected_hash);
        if !matches_dir {
            return;
        }
        let path = project_dir.join("folder.json");
        if let Ok(meta) = std::fs::symlink_metadata(&path)
            && meta.file_type().is_file()
            && meta.len() <= 16 * 1024
            && let Ok(text) = std::fs::read_to_string(&path)
            && let Ok(val) = serde_json::from_str::<serde_json::Value>(&text)
            && val["schema_version"].as_str() == Some("metacodes.project_folder.v1")
            && val["path"].as_str() == Some(canonical.as_str())
        {
            return;
        }
        let payload = serde_json::json!({
            "schema_version": "metacodes.project_folder.v1",
            "path": canonical,
        })
        .to_string();
        let mut bytes = payload.into_bytes();
        bytes.push(b'\n');
        let _ = write_private_file(&path, &bytes);
    }

    fn hint_other_folder_matches(&self, query: &str) -> Option<String> {
        let trimmed = query.trim();
        if trimmed.is_empty() {
            return None;
        }
        let call = self.api.transcript().list_sessions()?;
        let cwd = self.config.workspace_root.display().to_string();
        let request = serde_json::json!({
            "cwd": cwd,
            "scope": "all",
            "query": trimmed,
            "match_mode": "exact_or_substring",
            "source": "all",
            "sort": "updated_desc",
            "include_archived": false,
            "limit": 1000,
        })
        .to_string();
        let json = self.runtime_json(call, &request).ok()?;
        let entries = crate::app::sessions::parse(&json).ok()?;
        let mut folders: Vec<String> = Vec::new();
        for entry in entries.iter().filter(|e| !e.in_current_folder) {
            let label = if crate::app::sessions::is_metawork_automatic(entry) {
                "MetaWork (no folder)".to_string()
            } else if let Some(path) = entry.folder.as_deref().filter(|p| !p.is_empty()) {
                crate::term::title::sanitize(path)
            } else {
                "unknown folder".to_string()
            };
            if !folders.contains(&label) {
                folders.push(label);
                if folders.len() >= 3 {
                    break;
                }
            }
        }
        if folders.is_empty() {
            return None;
        }
        let clean_query = crate::term::title::sanitize(trimmed);
        Some(format!(
            "error: --resume: no session matching '{clean_query}' in this directory. Found in another folder: {}. Run `metacodes --resume` to pick and switch folders.",
            folders.join(", ")
        ))
    }

    fn startup_alerts(&mut self) {
        if !self.config.full_tools {
            return;
        }
        let cwd = self.config.workspace_root.display().to_string();
        let mut problems = super::ConfigProblems {
            hooks: self.hook_problems(),
            ..Default::default()
        };
        if let Some(call) = self.api.agents().list()
            && let Ok(text) = self.runtime_json(
                call,
                &serde_json::json!({ "workspace_root": cwd }).to_string(),
            )
        {
            let value: serde_json::Value = serde_json::from_str(&text).unwrap_or_default();
            problems.agents = value["load_failures"].as_array().map_or(0, Vec::len)
                + value["agents"].as_array().map_or(0, |agents| {
                    agents
                        .iter()
                        .filter(|a| a["missing_description"].as_bool() == Some(true))
                        .count()
                });
        }
        let home = super::home_dir();
        if let Some(request) =
            crate::app::skills::catalog_request(&cwd, home.as_deref(), Some(&self.config.state_dir))
            && let Ok(text) = self.skill_catalog(&request)
        {
            let value: serde_json::Value = serde_json::from_str(&text).unwrap_or_default();
            problems.skills = value["issues"].as_array().map_or(0, Vec::len);
        }
        self.problems = problems;
        if let Some(summary) = problems.summary() {
            self.alerts
                .push(format!("{}{summary}", super::CONFIG_PROBLEMS_PREFIX));
        }
    }

    fn hook_problems(&self) -> usize {
        let Some(Ok(report)) = &self.hooks else {
            return 0;
        };
        let value: serde_json::Value = serde_json::from_str(report).unwrap_or_default();
        value["problems"].as_array().map_or(0, Vec::len)
    }

    fn warn_of_hook_problems(&self) {
        let problems = super::ConfigProblems {
            hooks: self.hook_problems(),
            ..Default::default()
        };
        if let Some(summary) = problems.summary() {
            (self.bridge.sink)(KernelMsg::Warning(format!(
                "{}{summary}",
                super::CONFIG_PROBLEMS_PREFIX
            )));
        }
    }

    fn prepare_session(&mut self) -> Result<(), KernelError> {
        self.apply_route()?;
        self.apply_directories()?;
        self.load_hooks();
        self.apply_run_policy()
    }

    fn load_hooks(&mut self) {
        if !self.config.full_tools {
            return;
        }
        let Some(call) = self.api.session_control().reload_hooks() else {
            return;
        };
        self.hooks = Some(self.session_json(call, "{}").map_err(|e| e.to_string()));
    }

    fn connect_mcp(&mut self) {
        if !self.config.switches.configured_mcp {
            return;
        }
        let root = self.config.workspace_root.display().to_string();
        let request = serde_json::json!({ "workspace_root": root, "cwd": root }).to_string();
        let connected = match self.api.mcp().connect_configured() {
            Some(call) => self.runtime_json(call, &request).is_ok(),
            None => false,
        };
        self.mcp_connected = connected;
    }

    fn follow_mcp(&mut self) -> bool {
        if !self.config.switches.configured_mcp || !self.mcp_connected {
            return false;
        }
        let Some(call) = self.api.mcp().connect_configured() else {
            return true;
        };
        let request = follow_mcp_request(
            &self.config.workspace_root.display().to_string(),
            &self.config.additional_dirs,
        );
        match self.runtime_json(call, &request) {
            Ok(_) => {}
            Err(err) if err.status == raw::METASK_AGENTCORE_STATUS_BUSY => {}
            Err(err) => {
                let why = if err.detail.is_empty() {
                    status_name(err.status)
                } else {
                    err.detail
                };
                (self.bridge.sink)(KernelMsg::Warning(format!(
                    "MCP servers were not checked for changes: {why}"
                )));
            }
        }
        true
    }

    fn model_tiers(&self) -> Option<serde_json::Value> {
        let route = self.config.route.as_ref()?;
        let call = self.api.models().resolve_selection()?;
        let mut tiers = serde_json::Map::new();
        for tier in ["low", "mid", "high"] {
            let request =
                serde_json::json!({ "input": tier, "provider": route.provider }).to_string();
            let Ok(text) = self.runtime_json(call, &request) else {
                continue;
            };
            let value: serde_json::Value = serde_json::from_str(&text).unwrap_or_default();
            let model = value["model"].as_str().filter(|m| !m.trim().is_empty());
            let Some(model) = model else {
                continue;
            };
            let mut entry = serde_json::json!({ "model": model });
            if let Some(effort) = value["effort"].as_str().filter(|e| !e.is_empty()) {
                entry["effort"] = serde_json::Value::String(effort.to_string());
            }
            tiers.insert(tier.into(), entry);
        }
        (!tiers.is_empty()).then_some(serde_json::Value::Object(tiers))
    }

    pub fn last_run_constraints(&self) -> Option<&str> {
        self.last_constraints.as_deref()
    }

    pub fn policy(&self) -> Option<String> {
        let mut switches = self.config.switches.clone();
        switches.configured_mcp = switches.configured_mcp && self.mcp_connected;
        if switches.model_tiers.is_none() && self.config.full_tools {
            switches.model_tiers = self.model_tiers();
        }
        policy_request(
            self.config.cost_budget_usd,
            &self.config.request_overrides,
            &switches,
        )
    }

    fn apply_run_policy(&mut self) -> Result<(), KernelError> {
        let Some(request) = self.policy() else {
            return Ok(());
        };
        let call = self
            .api
            .session_control()
            .set_run_policy()
            .ok_or_else(|| Self::missing("set_run_policy"))?;
        self.session_json(call, &request).map(|_| ())
    }

    fn apply_directories(&mut self) -> Result<(), KernelError> {
        if self.config.additional_dirs.is_empty() {
            return Ok(());
        }
        let request = serde_json::json!({ "directories": self.config.additional_dirs }).to_string();
        let call = self
            .api
            .session_control()
            .set_additional_directories()
            .ok_or_else(|| Self::missing("set_additional_directories"))?;
        self.session_json(call, &request).map(|_| ())
    }

    fn set_session_effort(&self, effort: Option<&str>) -> Result<(), KernelError> {
        let Some(call) = self.api.session_control().set_reasoning_effort() else {
            return Ok(());
        };
        let body = match effort {
            Some(level) => serde_json::json!({ "reasoning_effort": level }),
            None => serde_json::json!({ "reasoning_effort": null }),
        };
        self.session_json(call, &body.to_string()).map(|_| ())
    }

    fn apply_route(&mut self) -> Result<(), KernelError> {
        let Some(route) = self.config.route.as_ref() else {
            return Ok(());
        };
        let request = route.set_route_request();
        let effort = route.effort.clone();
        if effort.is_none() {
            let _ = self.set_session_effort(None);
        }
        let call = self
            .api
            .session_control()
            .set_route()
            .ok_or_else(|| Self::missing("set_route"))?;
        let applied = self.session_json(call, request.expose());
        drop(request);
        applied?;
        let _ = self.set_session_effort(effort.as_deref());
        Ok(())
    }

    fn metask_offers_auth(&self) -> Option<MetaskOffersAuth> {
        use crate::route::Origin;
        use crate::route::start::METASK;
        if let Some(route) = self.config.route.as_ref()
            && route.provider == METASK
        {
            return if route.origin == Origin::MetaskSignIn {
                Some(MetaskOffersAuth::Session)
            } else if !route.key.is_empty() {
                Some(MetaskOffersAuth::Key {
                    api_key: route.key.clone(),
                    base_url: (!route.base_url.is_empty()).then(|| route.base_url.clone()),
                })
            } else {
                Some(MetaskOffersAuth::Session)
            };
        }
        let binding = self.binding.as_ref()?;
        if !binding.metask_key_requested && binding.credentials.metask_session().is_some() {
            return Some(MetaskOffersAuth::Session);
        }
        if let Some(found) = binding.credentials.metask_key(binding.file_key_counts) {
            let base_url = binding
                .endpoint_override
                .as_ref()
                .filter(|(provider, _)| provider == METASK)
                .map(|(_, url)| url.clone());
            return Some(MetaskOffersAuth::Key {
                api_key: found.key,
                base_url,
            });
        }
        Some(MetaskOffersAuth::Session)
    }

    fn metask_refresh_request(&self) -> crate::route::Secret {
        build_metask_refresh_request(self.metask_offers_auth(), SUPPORTS_METASK_LIST_ROUTE)
    }

    fn route_for(
        &mut self,
        provider: Option<&str>,
        offer: Option<&str>,
        model: Option<&str>,
        effort: Option<String>,
        protocol: Option<crate::route::OpenAiProtocol>,
    ) -> Result<crate::route::Route, String> {
        use crate::route::catalog::Catalog;
        let binding = self
            .binding
            .take()
            .ok_or_else(|| "Unsupported".to_string())?;
        let result = (|| {
            let providers = crate::route::catalog::Providers::parse(&self.providers()?);
            let want = crate::route::catalog::Want {
                provider,
                offer_id: offer,
                model,
                channel: None,
                protocol,
                route_named: false,
                require_listed_model: false,
            };
            let picked = crate::route::catalog::pick(self, &providers, &want)?;
            let endpoint = binding
                .endpoint_override
                .as_ref()
                .filter(|(owner, _)| owner == &picked.offer.provider)
                .map(|(_, url)| url.as_str());
            let binder = crate::route::start::Binder {
                credentials: &binding.credentials,
                providers: &providers,
                now: crate::route::start::now_seconds(),
                file_key_counts: binding.file_key_counts,
                metask_key_requested: binding.metask_key_requested,
            };
            binder
                .bind(self, &picked, endpoint, effort)
                .map_err(|refusal| match refusal {
                    crate::route::start::Bind::Refused(why) => why,
                    crate::route::start::Bind::Missing(reason) => {
                        crate::route::short_reason(&reason)
                    }
                })
        })();
        self.binding = Some(binding);
        result
    }

    fn cancel_running_agents(&mut self) {
        let (Some(list), Some(cancel)) = (self.api.jobs().list(), self.api.jobs().cancel()) else {
            return;
        };
        let Ok(text) = self.json_call(list, "{}") else {
            return;
        };
        let jobs: serde_json::Value = serde_json::from_str(&text).unwrap_or_default();
        for job in jobs["agent"].as_array().into_iter().flatten() {
            if job["status"].as_str() != Some("running") {
                continue;
            }
            let Some(id) = job["id"].as_str() else {
                continue;
            };
            let request = serde_json::json!({"kind": "agent", "id": id}).to_string();
            let _ = self.json_call(cancel, &request);
        }
    }

    fn settle_once(&mut self) -> bool {
        let followed = self.follow_chat_completions_move();
        if self.is_running() || !self.once.as_ref().is_some_and(|o| o.used) {
            return followed;
        }
        let Some(once) = self.once.take() else {
            return followed;
        };
        self.join_worker();
        self.switch_route(once.previous).is_ok() || followed
    }

    fn send_notices(&mut self) {
        for notice in std::mem::take(&mut self.notices) {
            (self.bridge.sink)(KernelMsg::Warning(notice));
        }
    }

    fn follow_chat_completions_move(&mut self) -> bool {
        if self.is_running() {
            return false;
        }
        let pending = self.bridge.moved_run.load(Ordering::SeqCst);
        if pending == 0 {
            return false;
        }
        self.join_worker();
        let Some(followed) = self.chat_completions_route() else {
            return false;
        };
        let _ =
            self.bridge
                .moved_run
                .compare_exchange(pending, 0, Ordering::SeqCst, Ordering::SeqCst);
        followed
    }

    fn chat_completions_route(&mut self) -> Option<bool> {
        use crate::route::catalog::Catalog;
        let Some(current) = self.config.route.clone() else {
            return Some(false);
        };
        let request = serde_json::json!({ "provider": current.provider }).to_string();
        let offers = crate::route::catalog::parse_offers(&self.offers(&request).ok()?);
        let Some(offer_id) = crate::route::catalog::chat_completions_offer(
            &current.provider,
            &current.protocol,
            &current.model,
            &offers,
        ) else {
            return Some(false);
        };
        let moved = self
            .route_for(None, Some(&offer_id), None, current.effort.clone(), None)
            .ok()?;
        if let Err(err) = self.switch_route(moved.clone()) {
            self.notices.push(format!(
                "Metask serves {} on Chat Completions now, but this session could not switch to it ({err}); it is tried again before the next turn.",
                current.model
            ));
            return None;
        }
        self.notices.push(format!(
            "Switched {} to Chat Completions: the Metask gateway now offers it only there.",
            current.model
        ));
        if let Some(once) = self.once.as_mut()
            && once.previous.provider == current.provider
            && once.previous.model == current.model
            && once.previous.protocol == current.protocol
        {
            once.previous = crate::route::Route {
                effort: once.previous.effort.clone(),
                ..moved
            };
        }
        Some(true)
    }

    fn switch_route(&mut self, route: crate::route::Route) -> Result<(), String> {
        let was_unbound = self.is_unbound();
        let previous = self.config.route.replace(route);
        if let Err(err) = self.apply_route() {
            let previous_effort = previous.as_ref().and_then(|r| r.effort.clone());
            self.config.route = previous;
            if let Some(effort) = previous_effort.as_deref() {
                let _ = self.set_session_effort(Some(effort));
            }
            return Err(err.to_string());
        }
        if let Some(binding) = &mut self.binding {
            binding.unbound = None;
            binding.started_without_metask_sign_in = false;
            binding.model_choice_pending = false;
            binding.first_start = false;
        }
        if was_unbound && let Err(err) = self.reopen_with_journal() {
            (self.bridge.sink)(KernelMsg::Warning(format!(
                "The session for the selected model could not be opened ({err}); it is retried before the next turn."
            )));
        }
        self.note_failure_route();
        Ok(())
    }

    fn reopen_with_journal(&mut self) -> Result<(), String> {
        if self.reopen == Reopen::Settled || self.is_unbound() || self.is_running() {
            return Ok(());
        }
        self.join_worker();
        self.join_interview();
        self.finish_compaction();
        self.finish_shell();
        let mut reopen = self.reopen;
        let result = reopen.run(self);
        self.reopen = reopen;
        result
    }

    fn renew_metask_sign_in(&mut self) -> bool {
        self.settle_refresh();
        let Some(current) = self
            .config
            .route
            .as_ref()
            .filter(|route| route.provider == crate::route::start::METASK)
            .map(|route| route.key.clone())
        else {
            return false;
        };
        let Some(binding) = self.binding.take() else {
            return false;
        };
        let renewed = (|| {
            if binding.metask_key_requested {
                return None;
            }
            let now = crate::route::start::now_seconds();
            let stored = binding.credentials.metask_session()?;
            if stored.fresh(now) && stored.access == current {
                return None;
            }
            let providers = crate::route::catalog::Providers::default();
            let binder = crate::route::start::Binder {
                credentials: &binding.credentials,
                providers: &providers,
                now,
                file_key_counts: binding.file_key_counts,
                metask_key_requested: false,
            };
            let (found, _) = binder.metask_session_key(self)?;
            (found.key != current).then_some(found.key)
        })();
        self.binding = Some(binding);
        let Some(key) = renewed else {
            return false;
        };
        let Some(route) = self.config.route.as_mut() else {
            return false;
        };
        let previous = std::mem::replace(&mut route.key, key);
        if self.apply_route().is_err() {
            if let Some(route) = self.config.route.as_mut() {
                route.key = previous;
            }
            return false;
        }
        true
    }

    fn note_failure_route(&mut self) {
        use crate::route::catalog::Catalog;
        let Some(id) = self.config.route.as_ref().map(|r| r.provider.clone()) else {
            self.failure_route = None;
            return;
        };
        let providers = self.providers().unwrap_or_default();
        let status = self
            .slot_json(super::Slot::AuthStatus, "")
            .unwrap_or_default();
        self.failure_route = crate::app::next_step::route_of(&id, &providers, &status);
    }

    pub fn session_id(&self) -> Option<String> {
        self.bridge.session_id.lock().ok().and_then(|s| s.clone())
    }

    pub fn announced_resume_label(&self) -> Option<&str> {
        self.announced_resume_label.as_deref()
    }

    pub fn is_running(&self) -> bool {
        self.running.load(Ordering::SeqCst)
    }

    fn opener(&self) -> Opener {
        Opener {
            library: self.library(),
            config: self.config.clone(),
            bridge: self.bridge.clone(),
            unbound: self.is_unbound(),
        }
    }

    fn create_session(
        &self,
        saved: Option<&str>,
        fresh: Option<&str>,
    ) -> Result<(*mut raw::metask_agentcore_session, RunJournal), KernelError> {
        self.opener().create(saved, fresh, SyncGate::Open)
    }

    fn note_abandoned(&self) {
        let Some(describe) = self.api.session_control().describe() else {
            return;
        };
        if let Ok(text) = self.session_query(describe) {
            self.bridge.note_abandoned(&text);
        }
    }

    fn destroy_session(&mut self) -> Result<(), KernelError> {
        if self.session.is_null() {
            return Ok(());
        }
        self.join_session_job();
        let mut diagnostic = self.api.owned_buffer();
        let Some(destroy) = self.api.session().destroy() else {
            return Err(Self::missing("session destroy"));
        };
        let status = unsafe { destroy(self.session, diagnostic.as_mut_ptr()) };
        check(status, &diagnostic)?;
        self.session = ptr::null_mut();
        Ok(())
    }

    fn replace_session(
        &mut self,
        fresh: *mut raw::metask_agentcore_session,
    ) -> Result<(), KernelError> {
        match self.destroy_session() {
            Ok(()) => {
                self.session = fresh;
                self.bridge.unsaved_save.store(false, Ordering::SeqCst);
                Ok(())
            }
            Err(err) => {
                self.discard_session(fresh);
                Err(err)
            }
        }
    }

    fn discard_session(&mut self, unused: *mut raw::metask_agentcore_session) {
        let current = std::mem::replace(&mut self.session, unused);
        let _ = self.destroy_session();
        self.session = current;
    }

    fn replace_with_prepared(
        &mut self,
        fresh: *mut raw::metask_agentcore_session,
        prepare: impl FnOnce(&mut Self) -> Result<(), KernelError>,
    ) -> Result<(), KernelError> {
        let hooks = self.hooks.clone();
        let previous = std::mem::replace(&mut self.session, fresh);
        let prepared = prepare(self);
        self.session = previous;
        let replaced = match prepared {
            Ok(()) => self.replace_session(fresh),
            Err(err) => {
                self.discard_session(fresh);
                Err(err)
            }
        };
        if replaced.is_err() {
            self.hooks = hooks;
        } else if hooks.is_none() {
            self.warn_of_hook_problems();
        }
        replaced
    }

    fn prepare_opened(
        &mut self,
        opened_with: Option<crate::route::Route>,
    ) -> Result<(), KernelError> {
        self.send_permission_mode(&self.config.permission_mode)?;
        self.send_permission_rules(&self.config.permission_rules)?;
        if self.config.route.is_none()
            && let Some(route) = opened_with
        {
            self.clear_route(route)?;
        }
        self.prepare_session()
    }

    fn clear_route(&mut self, mut route: crate::route::Route) -> Result<(), KernelError> {
        route.base_url = UNBOUND_BASE_URL.to_string();
        route.key = crate::route::Secret::new(UNBOUND_KEY);
        route.effort = None;
        self.config.route = Some(route);
        let cleared = self.apply_route();
        self.config.route = None;
        cleared
    }

    fn send_permission_mode(&self, mode: &str) -> Result<(), KernelError> {
        let mode = crate::app::reports::canonical_mode(mode);
        let code = sys::permission_mode_code(mode).ok_or_else(|| KernelError {
            status: raw::METASK_AGENTCORE_STATUS_INVALID_ARGUMENT,
            detail: format!("unknown permission mode {mode}"),
        })?;
        let call = self
            .api
            .session_control()
            .update_permission_mode()
            .ok_or_else(|| Self::missing("update_permission_mode"))?;
        let mut error = self.api.owned_buffer();
        let status = unsafe { call(self.session, code, error.as_mut_ptr()) };
        check(status, &error)
    }

    fn send_permission_rules(&self, rules: &super::PermissionRules) -> Result<(), KernelError> {
        let call = self
            .api
            .session_control()
            .update_permission_rules()
            .ok_or_else(|| Self::missing("update_permission_rules"))?;
        let views = RuleViews::new(rules);
        let set = views.set();
        let mut error = self.api.owned_buffer();
        let status = unsafe { call(self.session, &set, error.as_mut_ptr()) };
        check(status, &error)
    }

    fn entered(&mut self, journal: RunJournal, id: &str) {
        self.journal = journal;
        self.reopen = Reopen::for_journal(journal);
        self.note_abandoned();
        self.persisted = true;
        self.goal_cleared = false;
        self.config.resume_session_id = Some(id.to_string());
        if let Ok(mut slot) = self.bridge.session_id.lock() {
            *slot = Some(id.to_string());
        }
        self.rebind_skills();
        self.hold_anchor();
    }

    fn forget_preset(&mut self) {
        if let Some(binding) = &mut self.binding {
            binding.preset = None;
        }
    }

    fn join_interview(&mut self) {
        if let Some(handle) = self.interview.take() {
            let _ = handle.join();
        }
    }

    fn start_interview(&mut self, request: &str) -> Result<(), String> {
        if self.is_running() {
            return Err(status_name(raw::METASK_AGENTCORE_STATUS_BUSY));
        }
        if self.is_unbound() {
            return Err(self.unbound_refusal().to_string());
        }
        self.join_worker();
        self.join_interview();
        self.finish_compaction();
        self.finish_shell();
        let call = self
            .api
            .teamwork()
            .interview()
            .ok_or_else(|| "teamwork interview slot missing".to_string())?;
        self.running.store(true, Ordering::SeqCst);
        let api = Shared(self.api);
        let session = Shared(self.session);
        let bridge = self.bridge.clone();
        let running = self.running.clone();
        let request = request.to_string();
        let spawned = std::thread::Builder::new()
            .name("agentcore-teamwork-interview".into())
            .stack_size(RUN_STACK_BYTES)
            .spawn(move || {
                let api = api;
                let session = session;
                let mut out = api.0.owned_buffer();
                let mut error = api.0.owned_buffer();
                let status = unsafe {
                    call(
                        session.0,
                        view(&request),
                        out.as_mut_ptr(),
                        error.as_mut_ptr(),
                    )
                };
                let result = check(status, &error)
                    .map(|()| buffer_text(&out))
                    .map_err(|err| err.to_string());
                running.store(false, Ordering::SeqCst);
                (bridge.sink)(KernelMsg::TeamworkInterviewed(result));
            });
        match spawned {
            Ok(handle) => {
                self.interview = Some(handle);
                self.persisted = true;
                Ok(())
            }
            Err(err) => {
                self.running.store(false, Ordering::SeqCst);
                Err(err.to_string())
            }
        }
    }

    fn join_worker(&mut self) {
        if let Some(worker) = self.worker.take() {
            let _ = worker.handle.join();
        }
    }

    pub fn abort_run(&mut self) -> Result<(), KernelError> {
        let Some(worker) = &self.worker else {
            return Ok(());
        };
        if !self.is_running() {
            return Ok(());
        }
        let run_id = worker.run_id;
        if let Ok(mut slot) = self.bridge.pending.lock() {
            self.bridge.aborting.store(true, Ordering::SeqCst);
            slot.take();
        }
        let mut diagnostic = self.api.owned_buffer();
        let abort = self.api.session().abort().ok_or(KernelError {
            status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
            detail: "abort slot missing".into(),
        })?;
        let status = unsafe {
            abort(
                self.session,
                run_id,
                raw::METASK_AGENTCORE_ABORT_USER_REQUEST,
                diagnostic.as_mut_ptr(),
            )
        };
        match status {
            raw::METASK_AGENTCORE_STATUS_STALE_RUN | raw::METASK_AGENTCORE_STATUS_TOO_LATE => {
                Ok(())
            }
            other => check(other, &diagnostic),
        }
    }

    pub fn wait_idle(&mut self) {
        self.join_worker();
    }

    fn start_run(&mut self, kind: u32, text: &str, source: RunSource) -> Result<(), String> {
        self.start_run_with(kind, text, None, source)
    }

    fn start_run_with(
        &mut self,
        kind: u32,
        text: &str,
        skill: Option<super::SkillRun>,
        source: RunSource,
    ) -> Result<(), String> {
        if self.is_running() {
            return Err(status_name(raw::METASK_AGENTCORE_STATUS_BUSY));
        }
        if self.is_unbound() {
            return Err(self.unbound_refusal().to_string());
        }
        self.reopen_with_journal().map_err(|err| {
            format!(
                "This turn did not start: the session for the selected model could not be opened ({err})."
            )
        })?;
        self.renew_metask_sign_in();
        self.settle_once();
        self.send_notices();
        self.join_session_job();
        self.join_worker();
        self.finish_compaction();
        self.finish_shell();
        self.session_changes();
        let mcp_describe = self
            .follow_mcp()
            .then(|| self.api.mcp().describe())
            .flatten();
        let runtime = Shared(self.runtime.raw);
        let run_fn = self
            .api
            .session()
            .run_input_constrained()
            .ok_or_else(|| "run_input_constrained slot missing".to_string())?;
        let describe = self.api.session_control().describe();
        let constraints =
            super::protections::run_constraints(source, self.journal, self.config.stall_gate);
        self.last_constraints = Some(constraints.clone());
        let run_id = self.next_run;
        self.next_run += 1;
        self.running.store(true, Ordering::SeqCst);
        self.bridge.aborting.store(false, Ordering::SeqCst);
        self.bridge.root_run.store(run_id, Ordering::SeqCst);
        let api = Shared(self.api);
        let session = Shared(self.session);
        let bridge = self.bridge.clone();
        let running = self.running.clone();
        let text = text.to_string();
        let skill = skill.map(|run| {
            let arguments = if run.values.is_empty() {
                String::new()
            } else {
                serde_json::json!({ "values": run.values }).to_string()
            };
            (run.skill_id, run.catalog_revision, arguments)
        });
        let lean_rules = super::lean_wait::RulesPlace::for_session(
            &self.config.state_dir,
            self.config.sessions_dir.as_deref(),
            &self.config.workspace_root,
            &self.session_id().unwrap_or_default(),
        );
        let watch_lean = constraints_enforce_project_rules(&constraints)
            && has_active_project_rules(&lean_rules.lookup());
        let lean_state_dir = self.config.state_dir.clone();
        let lean_prefix_dir = watch_lean.then(detect_prefix_dir).flatten();
        let max_turns = self.config.max_turns;
        let spawned = std::thread::Builder::new()
            .name(format!("agentcore-run-{run_id}"))
            .stack_size(RUN_STACK_BYTES)
            .spawn(move || {
                let api = api;
                let session = session;
                let runtime = runtime;
                if let Some(describe) = mcp_describe
                    && !wait_for_mcp(&api.0, runtime.0, describe, &bridge)
                {
                    bridge.cancel_pending();
                    bridge.end_root_run(run_id);
                    running.store(false, Ordering::SeqCst);
                    (bridge.sink)(KernelMsg::RunEnded(RunEnd::new(RunOutcome::Aborted, None)));
                    return;
                }
                let lean_done = Arc::new(AtomicBool::new(false));
                let lean_watcher = watch_lean
                    .then(|| {
                        spawn_lean_wait_watcher(
                            lean_done.clone(),
                            lean_prefix_dir,
                            lean_state_dir,
                            lean_rules,
                            bridge.clone(),
                        )
                    })
                    .flatten();
                let mut input: raw::metask_agentcore_run_input_v1 = unsafe { std::mem::zeroed() };
                input.struct_size = size_of::<raw::metask_agentcore_run_input_v1>() as u32;
                input.kind_code = kind;
                if kind == raw::METASK_AGENTCORE_RUN_INPUT_TEXT {
                    input.text = view(&text);
                }
                if let Some((skill_id, revision, arguments)) = &skill {
                    input.skill_id = view(skill_id);
                    input.catalog_revision = view(revision);
                    input.arguments_json = view(arguments);
                }
                let mut options: raw::metask_agentcore_run_options_v1 =
                    unsafe { std::mem::zeroed() };
                options.struct_size = size_of::<raw::metask_agentcore_run_options_v1>() as u32;
                options.max_turns = max_turns;
                let mut limits: raw::metask_agentcore_run_constraints_v1 =
                    unsafe { std::mem::zeroed() };
                limits.struct_size = size_of::<raw::metask_agentcore_run_constraints_v1>() as u32;
                limits.policy_json = view(&constraints);
                let mut result: raw::metask_agentcore_run_result_v1 = unsafe { std::mem::zeroed() };
                result.struct_size = size_of::<raw::metask_agentcore_run_result_v1>() as u32;
                let mut diagnostic = api.0.owned_buffer();
                let status = unsafe {
                    run_fn(
                        session.0,
                        run_id,
                        &input,
                        &options,
                        &limits,
                        &mut result,
                        diagnostic.as_mut_ptr(),
                    )
                };
                lean_done.store(true, Ordering::SeqCst);
                if let Some(watcher) = lean_watcher {
                    let _ = watcher.join();
                }
                if let Some(describe) = describe {
                    let mut out = api.0.owned_buffer();
                    let mut error = api.0.owned_buffer();
                    if unsafe { describe(session.0, out.as_mut_ptr(), error.as_mut_ptr()) }
                        == raw::METASK_AGENTCORE_STATUS_OK
                    {
                        bridge.note_abandoned(&buffer_text(&out));
                    }
                }
                note_save_outcome(
                    &bridge.unsaved_save,
                    result.transcript_outcome_code,
                    result.transcript_error_code,
                );
                if let Some(warning) =
                    unsaved_turn(result.transcript_outcome_code, result.transcript_error_code)
                {
                    (bridge.sink)(KernelMsg::Warning(warning));
                }
                let end = if status == raw::METASK_AGENTCORE_STATUS_OK {
                    RunEnd::stopped(
                        stop_reason(result.stop_reason_code),
                        result.turns,
                        result.tool_calls,
                    )
                } else {
                    RunEnd::new(
                        RunOutcome::Failed,
                        Some(
                            KernelError {
                                status,
                                detail: buffer_text(&diagnostic),
                            }
                            .to_string(),
                        ),
                    )
                };
                bridge.cancel_pending();
                bridge.end_root_run(run_id);
                running.store(false, Ordering::SeqCst);
                (bridge.sink)(KernelMsg::RunEnded(end));
            });
        match spawned {
            Ok(handle) => {
                self.worker = Some(Worker { handle, run_id });
                self.persisted = true;
                if let Some(once) = &mut self.once {
                    once.used = true;
                }
                Ok(())
            }
            Err(err) => {
                self.bridge.end_root_run(run_id);
                self.running.store(false, Ordering::SeqCst);
                Err(err.to_string())
            }
        }
    }

    fn submit_while_running(&mut self, text: &str) -> Result<u64, String> {
        let Some(worker) = &self.worker else {
            return Err(status_name(raw::METASK_AGENTCORE_STATUS_INVALID_STATE));
        };
        if !self.is_running() {
            return Err(status_name(raw::METASK_AGENTCORE_STATUS_INVALID_STATE));
        }
        let submit = self
            .api
            .session()
            .submit_input()
            .ok_or_else(|| "submit_input slot missing".to_string())?;
        let mut input: raw::metask_agentcore_submitted_input_v1 = unsafe { std::mem::zeroed() };
        input.struct_size = size_of::<raw::metask_agentcore_submitted_input_v1>() as u32;
        input.input_id = self.next_input.fetch_add(1, Ordering::SeqCst);
        input.text = view(text);
        let mut receipt: raw::metask_agentcore_input_receipt_v1 = unsafe { std::mem::zeroed() };
        receipt.struct_size = size_of::<raw::metask_agentcore_input_receipt_v1>() as u32;
        let mut diagnostic = self.api.owned_buffer();
        let status = unsafe {
            submit(
                self.session,
                worker.run_id,
                &input,
                &mut receipt,
                diagnostic.as_mut_ptr(),
            )
        };
        check(status, &diagnostic).map_err(|e| e.to_string())?;
        Ok(input.input_id)
    }
}

pub const SUPPORTS_SESSIONS_DIR: bool = sys::SUPPORTS_SESSIONS_DIR;
pub const SUPPORTS_METASK_LIST_ROUTE: bool = sys::SUPPORTS_METASK_LIST_ROUTE;
pub const SUPPORTS_AUTO_TITLE: bool = sys::SUPPORTS_AUTO_TITLE;
pub const SUPPORTS_RENAME_SESSION: bool = sys::SUPPORTS_RENAME_SESSION;
pub const ABI_REVISION: u32 = sys::ABI_REVISION;
pub const BUNDLE_VERSION: &str = sys::BUNDLE_VERSION;

fn build_metask_refresh_request(
    auth: Option<MetaskOffersAuth>,
    supports_metask_route: bool,
) -> crate::route::Secret {
    if !supports_metask_route {
        return crate::route::Secret::new(OFFERS_REFRESH);
    }
    let mut payload = match auth {
        Some(MetaskOffersAuth::Key { api_key, base_url }) => {
            let mut metask = serde_json::Map::new();
            metask.insert("via".into(), serde_json::Value::String("key".into()));
            metask.insert(
                "api_key".into(),
                serde_json::Value::String(api_key.expose().to_string()),
            );
            if let Some(url) = base_url.filter(|u| !u.is_empty()) {
                metask.insert("base_url".into(), serde_json::Value::String(url));
            }
            serde_json::json!({
                "refresh": true,
                "metask": serde_json::Value::Object(metask),
            })
        }
        Some(MetaskOffersAuth::Session) => serde_json::json!({
            "refresh": true,
            "metask": { "via": "session" },
        }),
        None => return crate::route::Secret::new(OFFERS_REFRESH),
    };
    let secret = crate::route::Secret::new(payload.to_string());
    if let Some(serde_json::Value::String(key)) =
        payload.get_mut("metask").and_then(|m| m.get_mut("api_key"))
    {
        drop(crate::route::Secret::new(std::mem::take(key)));
    }
    secret
}

fn create_runtime(api: sys::Api, config: &RealConfig) -> Result<RuntimeHandle, KernelError> {
    let state_dir = config.state_dir.display().to_string();
    let sessions_dir = config
        .sessions_dir
        .as_ref()
        .map(|p| p.display().to_string())
        .unwrap_or_default();
    let mut settings: raw::metask_agentcore_runtime_settings_v1 = unsafe { std::mem::zeroed() };
    settings.struct_size = size_of::<raw::metask_agentcore_runtime_settings_v1>() as u32;
    let (level, stderr) = match config.kernel_log {
        KernelLog::Suppressed => (
            raw::METASK_AGENTCORE_LOG_LEVEL_FROM_ENVIRONMENT,
            raw::METASK_AGENTCORE_LOG_STDERR_SUPPRESSED,
        ),
        KernelLog::Stderr => (
            raw::METASK_AGENTCORE_LOG_LEVEL_FROM_ENVIRONMENT,
            raw::METASK_AGENTCORE_LOG_STDERR_ALLOWED,
        ),
        KernelLog::Verbose => (
            raw::METASK_AGENTCORE_LOG_LEVEL_INFO,
            raw::METASK_AGENTCORE_LOG_STDERR_ALLOWED,
        ),
    };
    settings.log_level_code = level;
    settings.log_stderr_code = stderr;
    let kg_service = config
        .kg_service
        .as_ref()
        .map(|p| p.display().to_string())
        .unwrap_or_default();
    settings.kg_service_executable = view(&kg_service);
    settings.state_dir = view(&state_dir);
    settings.writer_product = view("metacodes");
    if !sys::set_runtime_settings_sessions_dir(&mut settings, view(&sessions_dir))
        && config.sessions_dir.is_some()
    {
        return Err(KernelError {
            status: raw::METASK_AGENTCORE_STATUS_INVALID_ARGUMENT,
            detail: "--sessions-dir requires AgentCore ABI revision 34 or newer".to_string(),
        });
    }
    settings.signal_policy_code = raw::METASK_AGENTCORE_SIGNAL_POLICY_SIGPIPE_IGNORED;
    settings.telemetry_code = raw::METASK_AGENTCORE_TELEMETRY_ON;
    settings.install_layout_code = if config.install_layout {
        raw::METASK_AGENTCORE_INSTALL_LAYOUT_RELEASE
    } else {
        raw::METASK_AGENTCORE_INSTALL_LAYOUT_DEVELOPMENT
    };
    let price_models: Vec<String> = config
        .model_prices
        .iter()
        .map(|p| p.model.clone())
        .collect();
    let prices: Vec<raw::metask_agentcore_model_price_v1> = config
        .model_prices
        .iter()
        .zip(&price_models)
        .map(|(p, model)| {
            let mut price: raw::metask_agentcore_model_price_v1 = unsafe { std::mem::zeroed() };
            price.struct_size = size_of::<raw::metask_agentcore_model_price_v1>() as u32;
            price.model = view(model);
            price.input_per_mtok = p.rates.input_per_mtok;
            price.output_per_mtok = p.rates.output_per_mtok;
            price.cache_read_per_mtok = p.rates.cache_read_per_mtok;
            price.cache_write_per_mtok = p.rates.cache_write_per_mtok;
            price
        })
        .collect();
    if !prices.is_empty() {
        settings.model_prices = prices.as_ptr();
        settings.model_price_count = prices.len() as u64;
    }
    let builtins = config.builtins();
    let tool_views: Vec<_> = builtins.iter().map(|t| view(t)).collect();
    let mut runtime_config: raw::metask_agentcore_runtime_config_v1 = unsafe { std::mem::zeroed() };
    runtime_config.struct_size = size_of::<raw::metask_agentcore_runtime_config_v1>() as u32;
    runtime_config.builtin_tools = if tool_views.is_empty() {
        ptr::null()
    } else {
        tool_views.as_ptr()
    };
    runtime_config.builtin_tool_count = tool_views.len() as u64;
    runtime_config.settings = &settings;
    runtime_config.preview = config.preview;
    runtime_config.progress_updates = u64::from(config.progress_updates);
    let create = api.runtime().create().ok_or(KernelError {
        status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
        detail: "runtime create slot missing".into(),
    })?;
    let mut runtime = ptr::null_mut();
    let mut diagnostic = api.owned_buffer();
    let status = unsafe {
        create(
            &runtime_config,
            ptr::null(),
            &mut runtime,
            diagnostic.as_mut_ptr(),
        )
    };
    check(status, &diagnostic)?;
    Ok(RuntimeHandle {
        api,
        raw: runtime,
        leak: false,
    })
}

pub fn spawn_locked(command: &mut Command) -> std::io::Result<Child> {
    let api = sys::Api::discover()
        .map_err(|e| std::io::Error::other(format!("agentcore discovery failed: {e:?}")))?;
    let runtime = api.runtime();
    let (Some(lock), Some(unlock)) = (runtime.lock_process_spawn(), runtime.unlock_process_spawn())
    else {
        return command.spawn();
    };
    unsafe { lock() };
    let child = command.spawn();
    unsafe { unlock() };
    child
}

impl Kernel for RealKernel {
    fn run_finished(&mut self) -> bool {
        if !self.is_running() {
            self.join_worker();
            self.persist_current_goal();
        }
        self.settle_once()
    }

    fn take_notices(&mut self) -> Vec<String> {
        std::mem::take(&mut self.notices)
    }

    fn interview_finished(&mut self) {
        if !self.is_running() {
            self.join_interview();
            self.persist_current_goal();
        }
    }

    fn compact_finished(&mut self) {
        self.finish_compaction();
    }

    fn shell_finished(&mut self) {
        self.finish_shell();
    }

    fn set_pending_input(&mut self, pending: bool) {
        self.bridge.queued_input.store(pending, Ordering::Release);
    }

    fn failure_route(&self) -> Option<crate::app::next_step::Route> {
        self.failure_route.clone()
    }

    fn mark_unbound(&mut self, why: &str) {
        self.once = None;
        self.failure_route = None;
        if self.is_running() {
            let _ = self.abort_run();
        }
        self.join_worker();
        self.cancel_running_agents();
        if let Some(route) = self.config.route.take() {
            let _ = self.clear_route(route);
        }
        self.config.api_key = crate::route::Secret::default();
        self.config.base_url.clear();
        if let Some(binding) = &mut self.binding {
            binding.unbound = Some(why.to_string());
            binding.started_without_metask_sign_in = false;
            binding.model_choice_pending = false;
            binding.endpoint_override = None;
        }
    }

    fn session_info(&self) -> SessionInfo {
        let unbound = self.binding.as_ref().and_then(|b| b.unbound.clone());
        let (model, model_line) = match (&self.config.route, &unbound) {
            (Some(route), _) => (route.model.clone(), route.model_line()),
            (None, Some(_)) => (
                String::new(),
                if self
                    .binding
                    .as_ref()
                    .is_some_and(|b| b.model_choice_pending)
                {
                    crate::app::startup::MODEL_UNCHOSEN_LINE.to_string()
                } else {
                    crate::app::startup::NOT_SET_LINE.to_string()
                },
            ),
            (None, None) => (
                self.config.model.clone(),
                crate::app::startup::model_line(
                    &self.config.model,
                    Some(CREDENTIAL_ORIGIN),
                    !self.config.api_key.is_empty(),
                ),
            ),
        };
        SessionInfo {
            version: env!("METACODES_VERSION").to_string(),
            model,
            model_line,
            cwd: self.config.workspace_root.display().to_string(),
            permission_mode: crate::app::reports::internal_mode(
                crate::app::reports::canonical_mode(&self.config.permission_mode),
            )
            .to_string(),
            bypass_disabled: self.config.bypass_disabled,
            auto_disabled: self.config.auto_disabled,
            unbound,
            started_without_metask_sign_in: self
                .binding
                .as_ref()
                .is_some_and(|b| b.started_without_metask_sign_in),
            first_start: self.binding.as_ref().is_some_and(|b| b.first_start),
            model_choice_pending: self
                .binding
                .as_ref()
                .is_some_and(|b| b.model_choice_pending),
            notices: self
                .config
                .startup_notices
                .iter()
                .cloned()
                .chain(
                    self.binding
                        .as_ref()
                        .map(|b| b.notices.clone())
                        .unwrap_or_default(),
                )
                .collect(),
            banner_alerts: self.alerts.clone(),
            config_problems: self.problems.summary(),
            preset: self.binding.as_ref().and_then(|b| b.preset.clone()),
        }
    }

    fn current_offer(&self) -> Option<String> {
        self.config.route.as_ref().and_then(|r| r.offer_id.clone())
    }

    fn route_summary(&self) -> Option<crate::route::RouteSummary> {
        self.config.route.as_ref().map(crate::route::Route::summary)
    }

    fn metask_refresh_endpoint(&self) -> Option<String> {
        use crate::route::start::METASK;
        if let Some(route) = self.config.route.as_ref()
            && route.provider == METASK
            && !route.base_url.is_empty()
        {
            return Some(route.base_url.clone());
        }
        let binding = self.binding.as_ref()?;
        let gateway_from_env = || {
            std::env::var("METASK_GATEWAY_URL")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        };
        if !binding.metask_key_requested
            && let Some(session) = binding.credentials.metask_session()
        {
            return session
                .gateway
                .or_else(gateway_from_env)
                .or_else(|| Some("https://napi.metask.ai".to_string()));
        }
        if binding
            .credentials
            .metask_key(binding.file_key_counts)
            .is_some()
        {
            return binding
                .endpoint_override
                .as_ref()
                .filter(|(provider, _)| provider == METASK)
                .map(|(_, url)| url.clone())
                .or_else(gateway_from_env)
                .or_else(|| Some("https://napi.metask.ai".to_string()));
        }
        None
    }

    fn start_model_source(&self) -> Option<crate::route::start::StartModelSource> {
        self.binding
            .as_ref()
            .and_then(|b| b.start_model_source.clone())
    }

    fn has_endpoint_override(&self) -> bool {
        self.binding
            .as_ref()
            .is_some_and(|b| b.endpoint_override.is_some())
    }

    fn select_offer(&mut self, commit: &crate::app::model_picker::Commit) -> Result<(), String> {
        if self.is_running() {
            return Err(status_name(raw::METASK_AGENTCORE_STATUS_BUSY));
        }
        self.join_worker();
        let effort = commit
            .controls
            .iter()
            .find(|(id, _)| id == "reasoning_effort")
            .map(|(_, v)| v.clone());
        self.settle_once();
        self.send_notices();
        let route = self.route_for(None, Some(&commit.offer_id), None, effort.clone(), None)?;
        let previous = self.config.route.clone();
        self.switch_route(route)?;
        self.forget_preset();
        self.once = match (commit.scope, self.once.take(), previous) {
            (crate::app::model_picker::Scope::Once, Some(kept), _) => Some(kept),
            (crate::app::model_picker::Scope::Once, None, Some(previous)) => Some(OnceRoute {
                previous,
                used: false,
            }),
            _ => None,
        };
        if commit.scope == crate::app::model_picker::Scope::Global {
            let route = self.config.route.as_ref().expect("route just set");
            let request = serde_json::json!({
                "provider": route.provider,
                "model": route.model,
                "effort": effort,
            })
            .to_string();
            let call = self
                .api
                .provider()
                .set_default()
                .ok_or_else(|| Self::missing("provider set_default").to_string())?;
            self.runtime_json(call, &request)
                .map_err(|e| e.to_string())?;
        }
        Ok(())
    }

    fn rebind(
        &mut self,
        provider: &str,
        model: Option<&str>,
        effort: Option<&str>,
    ) -> Result<(), String> {
        if self.is_running() {
            return Err(status_name(raw::METASK_AGENTCORE_STATUS_BUSY));
        }
        self.join_worker();
        let route = self.route_for(
            Some(provider),
            None,
            model,
            effort.map(str::to_string),
            None,
        )?;
        self.switch_route(route)?;
        self.forget_preset();
        self.once = None;
        Ok(())
    }

    fn adopt_login(&mut self, provider: &str) -> Result<bool, String> {
        if provider == "metask" || self.is_running() {
            return Ok(false);
        }
        let Some(current) = self.config.route.as_ref() else {
            return Ok(false);
        };
        if current.provider != provider {
            return Ok(false);
        }
        let offer = current.offer_id.clone();
        let model = offer.is_none().then(|| current.model.clone());
        let effort = current.effort.clone();
        let base_url = current.base_url.clone();
        let protocol = crate::route::OpenAiProtocol::of_wire(&current.protocol);
        let route = self.route_for(
            Some(provider),
            offer.as_deref(),
            model.as_deref(),
            effort,
            protocol,
        )?;
        if route.base_url != base_url {
            return Ok(false);
        }
        self.switch_route(route)?;
        Ok(true)
    }

    fn adopt_metask_sign_out(&mut self) -> super::MetaskSignOut {
        use crate::route::credentials::AuthPrecedence;
        use crate::route::credentials::Origin;
        use crate::route::start::METASK;
        let has_metask_env_key = self
            .binding
            .as_ref()
            .and_then(|b| b.credentials.metask_env_key(b.file_key_counts));
        let kept_metask_route = self.config.route.as_ref().is_some_and(|r| {
            r.provider == METASK
                && (r.origin == Origin::Flag
                    || (r.origin == Origin::Metask
                        && has_metask_env_key.as_ref().is_some_and(|k| k == &r.key)))
        });
        let on_metask = self
            .config
            .route
            .as_ref()
            .is_some_and(|r| r.provider == METASK)
            && !kept_metask_route;
        if !on_metask {
            return super::MetaskSignOut::Kept;
        }
        if self.is_running() {
            let _ = self.abort_run();
        }
        self.join_worker();
        if has_metask_env_key.is_some() {
            let env_chosen = self.start_input.clone().and_then(|mut input| {
                input.flags.auth_precedence = Some(AuthPrecedence::ApiKeyFirst);
                input.now = crate::route::start::now_seconds();
                crate::route::start::choose(input, self).ok()
            });
            if let Some(chosen) = env_chosen {
                let env_key = chosen.credentials.metask_env_key(chosen.file_key_counts);
                if let Some(route) = chosen.route.filter(|r| {
                    r.provider == METASK
                        && r.origin == Origin::Metask
                        && env_key.as_ref().is_some_and(|k| k == &r.key)
                }) {
                    let label = format!("{} · {}", route.provider_name, route.model);
                    let credentials = chosen.credentials;
                    let file_key_counts = chosen.file_key_counts;
                    let metask_key_requested = chosen.metask_key_requested;
                    let preset = chosen.preset;
                    if self.switch_route(route).is_ok() {
                        if let Some(binding) = &mut self.binding {
                            binding.credentials = credentials;
                            binding.file_key_counts = file_key_counts;
                            binding.metask_key_requested = metask_key_requested;
                            binding.preset = preset;
                        }
                        return super::MetaskSignOut::Switched(label);
                    }
                }
            }
        }
        let chosen = self.start_input.clone().and_then(|mut input| {
            input.flags = input.flags.session_wide();
            input.env = input
                .env
                .without(crate::route::credentials::METASK_API_KEY_ENV);
            input.now = crate::route::start::now_seconds();
            crate::route::start::choose(input, self).ok()
        });
        if let Some(chosen) = chosen
            && let Some(route) = chosen.route.filter(|r| r.provider != METASK)
        {
            let label = format!("{} · {}", route.provider_name, route.model);
            let credentials = chosen.credentials;
            if self.switch_route(route).is_ok() {
                if let Some(binding) = &mut self.binding {
                    binding.credentials = credentials;
                    binding.preset = chosen.preset;
                }
                return super::MetaskSignOut::Switched(label);
            }
        }
        self.mark_unbound(super::SIGNED_OUT_UNBOUND);
        super::MetaskSignOut::Unbound(super::SIGNED_OUT_UNBOUND.to_string())
    }

    fn run_input(&mut self, text: &str) -> Result<(), String> {
        self.start_run(
            raw::METASK_AGENTCORE_RUN_INPUT_TEXT,
            text,
            RunSource::Prompt,
        )
    }

    fn run_macro(&mut self, text: &str) -> Result<(), String> {
        self.start_run(raw::METASK_AGENTCORE_RUN_INPUT_TEXT, text, RunSource::Macro)
    }

    fn submit_input(&mut self, text: &str) -> Result<u64, String> {
        self.submit_while_running(text)
    }

    fn abort(&mut self) {
        if self.compaction_active() {
            self.abort_compaction();
        } else if self.shell_active() {
            self.abort_shell();
        } else {
            let _ = self.abort_run();
        }
    }

    fn answer(&mut self, response: UiResponse) {
        let sender = self.bridge.pending.lock().ok().and_then(|mut s| s.take());
        if let Some(tx) = sender {
            let _ = tx.send(response);
        }
    }

    fn new_session(&mut self) -> Result<(), String> {
        if self.is_running() {
            return Err(status_name(raw::METASK_AGENTCORE_STATUS_BUSY));
        }
        self.join_session_job();
        self.join_worker();
        self.join_interview();
        self.finish_compaction();
        self.finish_shell();
        self.save_goal_before_leaving();
        let (fresh, journal) = self.create_session(None, None).map_err(|e| e.to_string())?;
        self.replace_with_prepared(fresh, Self::prepare_session)
            .map_err(|e| e.to_string())?;
        self.journal = journal;
        self.reopen = Reopen::for_journal(journal);
        if let Ok(mut slot) = self.bridge.session_id.lock() {
            slot.take();
        }
        self.note_abandoned();
        self.persisted = false;
        self.goal_cleared = false;
        self.config.resume_session_id = None;
        self.rebind_skills();
        self.new_session_opened();
        Ok(())
    }

    fn saved_messages(&mut self) -> Vec<SavedMessage> {
        match self.config.resume_session_id.clone() {
            Some(id) => self.read_session(&id),
            None => Vec::new(),
        }
    }

    fn call(&mut self, call: &super::Call) -> Result<super::Reply, String> {
        if self.is_running() {
            let reloads_hooks = matches!(call, super::Call::Json(super::Slot::ReloadHooks, _))
                && self.hooks.is_none();
            if !call.overlaps_run() || reloads_hooks {
                return Err(status_name(raw::METASK_AGENTCORE_STATUS_BUSY));
            }
        } else if *call != super::Call::Conversation {
            self.join_worker();
        }
        self.dispatch_call(call).map_err(|e| e.to_string())
    }

    fn start_all_sessions_list(&mut self, seq: u64, query: &super::SessionListQuery) {
        let Some(call) = self.api.transcript().list_sessions() else {
            return;
        };
        let need_spawn = {
            let mut state = self
                .all_sessions_state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.pending = Some((seq, query.clone()));
            if state.busy {
                false
            } else {
                state.busy = true;
                true
            }
        };
        if !need_spawn {
            return;
        }
        if let Some(handle) = self.all_sessions_worker.take() {
            let _ = handle.join();
        }
        let cwd = self.config.workspace_root.display().to_string();
        let api = Shared(self.api);
        let runtime = Shared(self.runtime.raw);
        let sink = self.bridge.sink.clone();
        let state = self.all_sessions_state.clone();
        match std::thread::Builder::new()
            .name("agentcore-list-all".into())
            .stack_size(16 * 1024 * 1024)
            .spawn(move || {
                let api = api;
                let runtime = runtime;
                loop {
                    let next = {
                        let mut guard = state
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        match guard.pending.take() {
                            Some(item) => Some(item),
                            None => {
                                guard.busy = false;
                                None
                            }
                        }
                    };
                    let Some((seq, query)) = next else {
                        break;
                    };
                    let request = serde_json::json!({
                        "cwd": cwd,
                        "scope": "all",
                        "query": query.query,
                        "match_mode": "picker",
                        "source": query.source,
                        "sort": query.sort,
                        "include_archived": query.include_archived,
                        "limit": 1000,
                    })
                    .to_string();
                    let mut out = api.0.owned_buffer();
                    let mut error = api.0.owned_buffer();
                    let status = unsafe {
                        call(
                            runtime.0,
                            view(&request),
                            out.as_mut_ptr(),
                            error.as_mut_ptr(),
                        )
                    };
                    let listed = check(status, &error)
                        .map(|()| buffer_text(&out))
                        .map_err(|err| err.to_string());
                    sink(KernelMsg::AllSessionsListed { seq, listed });
                }
            }) {
            Ok(handle) => {
                self.all_sessions_worker = Some(handle);
            }
            Err(_) => {
                let mut guard = self
                    .all_sessions_state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                guard.busy = false;
                guard.pending = None;
            }
        }
    }

    fn switch_folder(
        &mut self,
        folder: &Path,
        target: &super::OpenTarget,
    ) -> Result<super::SwitchOutcome, String> {
        if self.is_running() {
            return Err(status_name(raw::METASK_AGENTCORE_STATUS_BUSY));
        }
        if !folder.is_dir() {
            return Err(format!("folder no longer exists ({})", folder.display()));
        }
        let new_workspace = crate::kernel::real_path(folder)
            .map_err(|e| format!("cannot resolve {}: {e}", folder.display()))?;
        let places = crate::app::settings::PermissionPlaces::discover(
            &new_workspace,
            self.config.workspace_home.clone(),
        )
        .with_cli(self.config.launch.cli_permissions.clone());
        let permission_rules = places.load_checked()?;
        let startup = places.startup(self.config.launch.cli_permission_mode.as_deref());

        let mut next_config = self.config.clone();
        next_config.workspace_root = new_workspace.clone();
        next_config.permission_mode = startup.mode.to_string();
        next_config.bypass_disabled = places.bypass_disabled();
        next_config.auto_disabled = places.auto_disabled();
        next_config.startup_notices = startup.notices;
        next_config.permission_rules = permission_rules;
        next_config.additional_dirs = self.config.launch.cli_add_dirs.clone();
        next_config.resume_session_id = Some(target.id.clone());
        next_config.resume_include_archived = true;
        next_config.resume_latest = false;
        next_config.announce_resume = false;
        next_config.open_resume_picker = false;
        next_config.new_session_id = None;
        next_config.view_when_held = self.shares();
        next_config.pick_when_refused = false;
        if self.start_input.is_some() {
            next_config.route = None;
            next_config.startup = Some(crate::route::start::StartInput {
                state_root: self.config.state_dir.clone(),
                cwd: new_workspace.clone(),
                flags: self.config.launch.cli_flags.clone(),
                env: crate::route::credentials::Env::process(),
                now: crate::route::start::now_seconds(),
            });
        } else {
            next_config.startup = None;
        }

        struct CwdRestore(Option<PathBuf>, KernelSink);
        impl Drop for CwdRestore {
            fn drop(&mut self) {
                if let Some(prev) = self.0.take()
                    && let Err(why) = std::env::set_current_dir(&prev)
                {
                    (self.1)(KernelMsg::Warning(format!(
                        "The working directory could not be set back to {}: {why}",
                        crate::app::sessions::shown(&prev.display().to_string())
                    )));
                }
            }
        }
        let mut cwd_restore = CwdRestore(std::env::current_dir().ok(), self.host_sink.clone());
        std::env::set_current_dir(&new_workspace)
            .map_err(|e| format!("cannot enter {}: {e}", new_workspace.display()))?;

        struct SwitchSinkState {
            live: Option<super::KernelSink>,
            buffered: Vec<KernelMsg>,
        }
        let switch_sink_state = Arc::new(Mutex::new(SwitchSinkState {
            live: None,
            buffered: Vec::new(),
        }));
        let buffered_state = switch_sink_state.clone();
        let buffered_sink: super::KernelSink = Arc::new(move |msg| {
            let live = {
                let mut guard = buffered_state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if let Some(live) = &guard.live {
                    Some(live.clone())
                } else {
                    guard.buffered.push(msg);
                    return;
                }
            };
            if let Some(live) = live {
                live(msg);
            }
        });

        let mut next = RealKernel::start(next_config, buffered_sink).map_err(|e| {
            if e.detail.is_empty() {
                e.to_string()
            } else {
                e.detail
            }
        })?;
        if self.shares() {
            next.begin();
        }
        let (messages, deferred_target) = if let Some(deferred) = next.deferred() {
            let held = next
                .probe(std::slice::from_ref(&deferred.id))
                .ok()
                .and_then(|mut probes| probes.pop())
                .and_then(|p| p.found.there())
                .is_some_and(|p| matches!(p.occupant, super::share::Occupant::Held(_)));
            if held {
                (Vec::new(), Some(deferred))
            } else {
                next.open_deferred()?;
                let msgs = next.read_session(&target.id);
                (msgs, None)
            }
        } else {
            let msgs = next.read_session(&target.id);
            (msgs, None)
        };

        cwd_restore.0 = None;
        if let Ok(mut state) = self.all_sessions_state.lock() {
            state.pending = None;
        }
        if let Some(worker) = self.all_sessions_worker.take() {
            let _ = worker.join();
        }
        self.join_session_job();
        self.join_interview();
        self.stop_compaction();
        self.stop_shell();
        self.save_goal_before_leaving();
        let live_sink = self.host_sink.clone();
        self.muted.store(true, Ordering::Release);
        let _ = self.kill_background_jobs();
        *self = next;
        {
            let mut guard = switch_sink_state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            for msg in std::mem::take(&mut guard.buffered) {
                live_sink(msg);
            }
            guard.live = Some(live_sink);
        }
        Ok(super::SwitchOutcome {
            messages,
            deferred_target,
        })
    }

    fn rename_session_in(
        &mut self,
        cwd: Option<&str>,
        session_id: &str,
        custom_title: &str,
    ) -> Result<String, String> {
        let Some(other_cwd) = cwd else {
            return self
                .call(&super::Call::RenameSession {
                    session_id: session_id.to_string(),
                    custom_title: custom_title.to_string(),
                })
                .map(|reply| match reply {
                    super::Reply::Json(json) => json,
                    _ => String::new(),
                });
        };
        let call = sys::transcript_rename(self.api.transcript())
            .ok_or_else(|| Self::unsupported("renaming a saved session").to_string())?;
        let request = serde_json::json!({
            "cwd": other_cwd,
            "session_id": session_id,
            "custom_title": custom_title,
        });
        self.runtime_json(call, &request.to_string())
            .map_err(|e| e.to_string())
    }

    fn state_root(&self) -> Option<PathBuf> {
        Some(self.config.state_dir.clone())
    }

    fn sharing(&self) -> bool {
        self.shares()
    }

    fn begin_sharing(&mut self) -> bool {
        self.begin()
    }

    fn startup_target(&self) -> Option<super::OpenTarget> {
        self.deferred()
    }

    fn open_startup_target(&mut self) -> Result<(), String> {
        self.open_deferred()
    }

    fn probe_sessions(&mut self, ids: &[String]) -> Result<Vec<super::share::Probe>, String> {
        self.probe(ids)
    }

    fn request_handoff(&mut self, session_id: &str) -> super::share::HandoffAnswer {
        self.ask_for(session_id)
    }

    fn cancel_handoff(
        &mut self,
        session_id: &str,
        request: &super::share::RequestId,
    ) -> Result<(), String> {
        self.withdraw(session_id, request)
    }

    fn poll_handoff(
        &mut self,
        host_wakeups: u32,
    ) -> Result<Option<super::share::SeenRequest>, String> {
        self.poll_requests(host_wakeups)
    }

    fn decline_handoff(
        &mut self,
        request: &super::share::RequestId,
        reason: super::share::HostReason,
    ) -> Result<(), String> {
        self.decline(request, reason)
    }

    fn abort_yield(&mut self) -> Result<(), String> {
        self.stay()
    }

    fn start_job(
        &mut self,
        id: super::share::JobId,
        job: &super::share::Job,
    ) -> Result<(), String> {
        self.begin_job(id, job)
    }

    fn fork_progress(&mut self, job: super::share::JobId) -> Option<super::share::ForkProgress> {
        self.copy_progress(job)
    }

    fn adopt_opened(&mut self, job: super::share::JobId) -> Result<(), String> {
        self.adopt(job)
    }

    fn discard_opened(&mut self, job: super::share::JobId) {
        self.discard(job);
    }

    fn release_session(&mut self, view: &str) -> Result<(), String> {
        self.release_to(view)
    }

    fn settle_for_exit(
        &mut self,
        clock: &super::share_steps::ExitClock,
        stop: &mut dyn FnMut(std::time::Duration) -> bool,
    ) -> super::share::Exit {
        self.settle(clock, stop)
    }

    fn save_unsaved(&self) -> bool {
        self.bridge.unsaved_save.load(Ordering::SeqCst)
    }

    fn wind_down(
        &mut self,
        clock: &super::share_steps::ExitClock,
        stop: &mut dyn FnMut(std::time::Duration) -> bool,
    ) -> bool {
        self.wind_down_run(clock, stop)
    }

    fn goal_anchor(&mut self) -> Option<super::share::ContentId> {
        self.stored_anchor()
    }

    fn store_goal_anchor(&mut self, content_id: Option<&super::share::ContentId>) {
        self.anchor_goal(content_id);
    }

    fn sessions_root(&self) -> Option<PathBuf> {
        self.config.sessions_dir.clone()
    }

    fn export_session(&mut self, dest_dir: &std::path::Path) -> Result<Option<String>, String> {
        let Some(id) = self.resume_id() else {
            return Ok(None);
        };
        let call = self
            .api
            .transcript()
            .export_session()
            .ok_or_else(|| Self::missing("transcript export_session").to_string())?;
        let request = serde_json::json!({
            "cwd": self.config.workspace_root.display().to_string(),
            "session_id": id,
            "dest_dir": dest_dir.display().to_string(),
        })
        .to_string();
        self.runtime_json(call, &request)
            .map(Some)
            .map_err(|e| e.to_string())
    }

    fn spawn(&mut self, command: &mut Command) -> std::io::Result<Child> {
        spawn_locked(command)
    }

    fn list_tasks(&mut self) -> Option<String> {
        let call = self.api.jobs().list_tasks()?;
        let mut out = self.api.owned_buffer();
        let mut error = self.api.owned_buffer();
        let request = "{}";
        let status = unsafe {
            call(
                self.session,
                view(request),
                out.as_mut_ptr(),
                error.as_mut_ptr(),
            )
        };
        (status == raw::METASK_AGENTCORE_STATUS_OK).then(|| buffer_text(&out))
    }

    fn agent_output(&mut self, id: &str) -> Result<String, String> {
        let call = self
            .api
            .jobs()
            .describe()
            .ok_or_else(|| Self::missing("jobs describe").to_string())?;
        let request = serde_json::json!({"kind": "agent", "id": id, "max_output_bytes": 16384});
        let text = self.json_call(call, &request.to_string())?;
        let value: serde_json::Value =
            serde_json::from_str(&text).map_err(|_| "InvalidResponse".to_string())?;
        Ok(value["output"]["tail"]
            .as_str()
            .unwrap_or_default()
            .to_string())
    }

    fn model_offers(&mut self) -> Result<String, String> {
        let call = self
            .api
            .models()
            .list_offers()
            .ok_or_else(|| Self::missing("list_offers").to_string())?;
        let mut out = self.api.owned_buffer();
        let mut error = self.api.owned_buffer();
        let status = unsafe {
            call(
                self.runtime.raw,
                view("{}"),
                out.as_mut_ptr(),
                error.as_mut_ptr(),
            )
        };
        check(status, &error)
            .map(|()| buffer_text(&out))
            .map_err(|e| e.to_string())
    }

    fn readiness(&mut self) -> super::ReadinessCheck {
        use crate::route::catalog::Catalog;
        let Some(binding) = self.binding.take() else {
            return super::ReadinessCheck::Unsupported;
        };
        let result = (|| {
            let listed = match self.providers() {
                Ok(listed) => listed,
                Err(err) => return super::ReadinessCheck::Failed(err),
            };
            if !crate::route::catalog::Providers::well_formed(&listed) {
                return super::ReadinessCheck::Failed(
                    "the provider list could not be read".to_string(),
                );
            }
            let providers = crate::route::catalog::Providers::parse(&listed);
            let binder = crate::route::start::Binder {
                credentials: &binding.credentials,
                providers: &providers,
                now: crate::route::start::now_seconds(),
                file_key_counts: binding.file_key_counts,
                metask_key_requested: binding.metask_key_requested,
            };
            let ready: Vec<String> = providers
                .list
                .iter()
                .filter(|entry| binder.has_credential(entry))
                .map(|entry| entry.id.clone())
                .collect();
            let local =
                crate::route::credentials::dotenv::path_in(binding.credentials.state_root());
            super::ReadinessCheck::Judged(super::Readiness {
                providers: ready,
                local_config: Some(local.display().to_string()),
                metask: super::MetaskCredential {
                    sign_in: binding.credentials.metask_session().is_some(),
                    key: binding
                        .credentials
                        .metask_key(binding.file_key_counts)
                        .is_some(),
                },
            })
        })();
        self.binding = Some(binding);
        result
    }

    fn refresh_offers(&mut self) -> Result<super::OffersAsk, String> {
        if let Some((ask, handle)) = &self.refresher
            && !handle.is_finished()
        {
            return Ok(*ask);
        }
        self.settle_refresh();
        let call = self
            .api
            .models()
            .list_offers()
            .ok_or_else(|| Self::missing("list_offers").to_string())?;
        let api = Shared(self.api);
        let runtime = Shared(self.runtime.raw);
        let sink = self.bridge.sink.clone();
        let ask = super::OffersAsk(self.offers_asked + 1);
        let request = self.metask_refresh_request();
        let handle = std::thread::Builder::new()
            .name("agentcore-offers-refresh".into())
            .stack_size(RUN_STACK_BYTES)
            .spawn(move || {
                let api = api;
                let runtime = runtime;
                let mut out = api.0.owned_buffer();
                let mut error = api.0.owned_buffer();
                let status = unsafe {
                    call(
                        runtime.0,
                        view(request.expose()),
                        out.as_mut_ptr(),
                        error.as_mut_ptr(),
                    )
                };
                drop(request);
                let listed = check(status, &error)
                    .map(|()| buffer_text(&out))
                    .map_err(|err| err.to_string());
                sink(KernelMsg::OffersRefreshed { ask, listed });
            })
            .map_err(|err| err.to_string())?;
        self.offers_asked = ask.0;
        self.refresher = Some((ask, handle));
        Ok(ask)
    }

    fn refresh_openrouter(
        &mut self,
        when: crate::route::openrouter_listing::When,
    ) -> Result<bool, String> {
        use crate::route::catalog::Catalog;
        use crate::route::openrouter_listing as listing;
        if self.listing.as_ref().is_some_and(|h| !h.is_finished()) {
            return Ok(true);
        }
        if let Some(handle) = self.listing.take() {
            let _ = handle.join();
        }
        let key_env = self
            .providers()
            .ok()
            .map(|listed| crate::route::catalog::Providers::parse(&listed))
            .and_then(|providers| {
                providers
                    .list
                    .into_iter()
                    .find(|entry| entry.id == listing::PROVIDER)
            })
            .map(|entry| entry.key_env)
            .filter(|names| !names.is_empty())
            .unwrap_or_else(|| vec![listing::DEFAULT_KEY_ENV.to_string()]);
        let Some(binding) = &self.binding else {
            return Ok(false);
        };
        let now = crate::route::start::now_seconds();
        let Some(found) = binding
            .credentials
            .provider_key(listing::PROVIDER, &key_env, now)
        else {
            return Ok(false);
        };
        let state_root = self.config.state_dir.clone();
        let url = listing::listing_url();
        if when == listing::When::MissingOrStale
            && listing::kept(&state_root, &url, now) == listing::Kept::Fresh
        {
            return Ok(false);
        }
        let sink = self.bridge.sink.clone();
        let handle = std::thread::Builder::new()
            .name("openrouter-listing".into())
            .spawn(move || {
                let result = listing::refresh(
                    spawn_locked,
                    listing::CURL,
                    &state_root,
                    &url,
                    found.key.expose(),
                    listing::RETRY_PAUSE,
                    crate::route::start::now_seconds,
                )
                .map_err(|fault| fault.failure());
                drop(found);
                sink(KernelMsg::OpenRouterListed(result));
            })
            .map_err(|err| err.to_string())?;
        self.listing = Some(handle);
        Ok(true)
    }

    fn take_due(&mut self) -> Result<Vec<String>, String> {
        if self.is_running() {
            return Ok(Vec::new());
        }
        let call = self
            .api
            .jobs()
            .take_due()
            .ok_or_else(|| Self::missing("jobs take_due").to_string())?;
        let text = self.json_call(call, r#"{"limit":1}"#)?;
        let value: serde_json::Value =
            serde_json::from_str(&text).map_err(|_| "InvalidResponse".to_string())?;
        Ok(value["prompts"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|p| p.as_str().map(str::to_string))
            .collect())
    }

    fn pending_wakeup(&mut self) -> Result<super::Wakeup, String> {
        let list = self
            .api
            .jobs()
            .list()
            .ok_or_else(|| Self::missing("jobs list").to_string())?;
        super::wakeup_in(&self.json_call(list, "{}")?)
    }

    fn cancel_wakeup(&mut self, wakeup: &super::ScheduledWakeup) -> Result<(), String> {
        let cancel = self
            .api
            .jobs()
            .cancel()
            .ok_or_else(|| Self::missing("jobs cancel").to_string())?;
        let request = serde_json::json!({"kind": "scheduled", "id": wakeup.id}).to_string();
        self.json_call(cancel, &request).map(|_| ())
    }

    fn kill_background_jobs(&mut self) -> Result<usize, String> {
        let list = self
            .api
            .jobs()
            .list()
            .ok_or_else(|| Self::missing("jobs list").to_string())?;
        let cancel = self
            .api
            .jobs()
            .cancel()
            .ok_or_else(|| Self::missing("jobs cancel").to_string())?;
        let jobs: serde_json::Value = serde_json::from_str(&self.json_call(list, "{}")?)
            .map_err(|_| "InvalidResponse".to_string())?;
        let mut killed = 0;
        for request in running_jobs(&jobs) {
            if self.json_call(cancel, &request.to_string()).is_ok() {
                killed += 1;
            }
        }
        Ok(killed)
    }

    fn cancel_agent(&mut self, id: &str) -> Result<(), String> {
        let call = self
            .api
            .jobs()
            .cancel()
            .ok_or_else(|| "jobs cancel slot missing".to_string())?;
        let request = serde_json::json!({"kind": "agent", "id": id});
        self.json_call(call, &request.to_string()).map(|_| ())
    }

    fn update_permission_rules(&mut self, rules: &super::PermissionRules) -> Result<(), String> {
        if self.is_running() {
            return Err(status_name(raw::METASK_AGENTCORE_STATUS_BUSY));
        }
        self.send_permission_rules(rules)
            .map_err(|e| e.to_string())?;
        self.config.permission_rules = rules.clone();
        Ok(())
    }

    fn set_permission_mode(&mut self, mode: &str) -> Result<(), String> {
        let mode = crate::app::reports::canonical_mode(mode);
        self.send_permission_mode(mode).map_err(|e| e.to_string())?;
        self.config.permission_mode = mode.to_string();
        Ok(())
    }

    fn run_shell(&mut self, command: &str) -> Result<String, String> {
        if self.is_running() {
            return Err(status_name(raw::METASK_AGENTCORE_STATUS_BUSY));
        }
        self.join_session_job();
        self.finish_shell();
        let call = self
            .api
            .session()
            .run_shell()
            .ok_or_else(|| "run_shell slot missing".to_string())?;
        let request = serde_json::json!({ "command": command }).to_string();
        let mut out = self.api.owned_buffer();
        let mut error = self.api.owned_buffer();
        let status = unsafe {
            call(
                self.session,
                view(&request),
                out.as_mut_ptr(),
                error.as_mut_ptr(),
            )
        };
        check(status, &error).map_err(|e| e.to_string())?;
        self.persisted = true;
        self.persist_current_goal();
        Ok(buffer_text(&out))
    }

    fn start_shell(&mut self, command: &str) -> Result<(), String> {
        if self.is_running() {
            return Err(status_name(raw::METASK_AGENTCORE_STATUS_BUSY));
        }
        self.join_session_job();
        self.join_worker();
        self.join_interview();
        self.finish_compaction();
        self.finish_shell();
        let call = self
            .api
            .session()
            .run_shell()
            .ok_or_else(|| "run_shell slot missing".to_string())?;
        self.session_changes();
        let shell_id = self.next_run;
        self.next_run += 1;
        let request = if self.api.session().abort_shell().is_some() {
            serde_json::json!({ "command": command, "operation_id": shell_id }).to_string()
        } else {
            serde_json::json!({ "command": command }).to_string()
        };
        self.running.store(true, Ordering::SeqCst);
        let api = Shared(self.api);
        let session = Shared(self.session);
        let bridge = self.bridge.clone();
        let running = self.running.clone();
        let spawned = std::thread::Builder::new()
            .name(format!("agentcore-shell-{shell_id}"))
            .stack_size(RUN_STACK_BYTES)
            .spawn(move || {
                let api = api;
                let session = session;
                let mut out = api.0.owned_buffer();
                let mut error = api.0.owned_buffer();
                let status = unsafe {
                    call(
                        session.0,
                        view(&request),
                        out.as_mut_ptr(),
                        error.as_mut_ptr(),
                    )
                };
                let outcome = check(status, &error)
                    .map(|()| buffer_text(&out))
                    .map_err(|err| err.to_string());
                let succeeded = outcome.is_ok();
                running.store(false, Ordering::SeqCst);
                (bridge.sink)(KernelMsg::ShellDone(outcome));
                succeeded
            });
        match spawned {
            Ok(handle) => {
                self.shell = Some(ShellRun {
                    id: shell_id,
                    handle,
                });
                Ok(())
            }
            Err(err) => {
                self.running.store(false, Ordering::SeqCst);
                Err(err.to_string())
            }
        }
    }

    fn resume_id(&self) -> Option<String> {
        self.persisted.then(|| self.session_id()).flatten()
    }

    fn open_session_id(&self) -> Option<String> {
        if self.session.is_null() {
            return None;
        }
        described_session_id(self.api, self.session).or_else(|| self.session_id())
    }

    fn resume_hint_target(&mut self) -> Option<String> {
        let id = self.resume_id()?;
        let listing = match self.dispatch_call(&super::Call::ListSessions) {
            Ok(super::Reply::Json(listing)) => Some(listing),
            _ => None,
        };
        Some(crate::app::sessions::hint_target(
            &id,
            listing.as_deref(),
            |query| {
                self.resolve_session(query, false, false)
                    .ok()
                    .map(|entry| entry.session_id)
            },
        ))
    }

    fn wants_resume_picker(&self) -> bool {
        self.config.open_resume_picker
    }

    fn failed_start(&self) -> Option<FailedStart> {
        self.failed_start.clone()
    }

    fn take_rebound_skills(&mut self) -> Option<Result<String, String>> {
        self.rebound_skills.take()
    }

    fn poll_events(&mut self) -> Result<(), String> {
        if self.session.is_null() || self.is_running() {
            return Ok(());
        }
        self.join_worker();
        let Some(call) = self.api.session_control().poll_events() else {
            return Ok(());
        };
        let mut error = self.api.owned_buffer();
        let status = unsafe { call(self.session, error.as_mut_ptr()) };
        check(status, &error).map_err(|e| e.to_string())
    }
}

impl ReopenSteps for RealKernel {
    fn open_durable(&mut self) -> Result<(), String> {
        let intended = self.config.new_session_id.clone();
        let (fresh, journal) = self
            .create_session(None, intended.as_deref())
            .map_err(|e| e.to_string())?;
        self.replace_session(fresh).map_err(|e| e.to_string())?;
        self.journal = journal;
        if let Ok(mut slot) = self.bridge.session_id.lock() {
            *slot = intended;
        }
        self.persisted = false;
        self.goal_cleared = false;
        self.new_session_opened();
        Ok(())
    }

    fn prepare(&mut self) -> Result<(), String> {
        self.prepare_session().map_err(|e| e.to_string())?;
        self.note_abandoned();
        self.rebind_skills();
        Ok(())
    }
}

impl Drop for RealKernel {
    fn drop(&mut self) {
        if self.abandoned() {
            self.runtime.leak = true;
            std::mem::forget(self.bridge.clone());
            return;
        }
        self.release_login();
        self.stop_compaction();
        self.stop_shell();
        let _ = self.abort_run();
        self.bridge.cancel_pending();
        self.join_worker();
        if let Ok(mut state) = self.all_sessions_state.lock() {
            state.pending = None;
        }
        if let Some(handle) = self.all_sessions_worker.take() {
            if handle.is_finished() {
                let _ = handle.join();
            } else {
                std::mem::forget(handle);
                self.runtime.leak = true;
            }
        }
        if let Some((_, handle)) = self.refresher.take() {
            if handle.is_finished() {
                let _ = handle.join();
            } else {
                std::mem::forget(handle);
                self.runtime.leak = true;
            }
        }
        if let Some(handle) = self.interview.take() {
            if !handle.is_finished() {
                std::mem::forget(handle);
                self.runtime.leak = true;
                return;
            }
            let _ = handle.join();
        }
        self.persist_current_goal();
        let session_open = self.destroy_session().is_err();
        if !self.end_jobs() || session_open {
            self.runtime.leak = true;
            std::mem::forget(self.bridge.clone());
        }
    }
}

impl RealKernel {
    fn json_call(
        &self,
        call: unsafe extern "C" fn(
            *mut raw::metask_agentcore_session,
            raw::metask_agentcore_bytes_view_v1,
            *mut raw::metask_agentcore_owned_bytes_v1,
            *mut raw::metask_agentcore_owned_bytes_v1,
        ) -> u32,
        request: &str,
    ) -> Result<String, String> {
        let mut out = self.api.owned_buffer();
        let mut error = self.api.owned_buffer();
        let status = unsafe {
            call(
                self.session,
                view(request),
                out.as_mut_ptr(),
                error.as_mut_ptr(),
            )
        };
        check(status, &error).map_err(|e| e.to_string())?;
        Ok(buffer_text(&out))
    }
}

struct RuleViews {
    allow: Vec<raw::metask_agentcore_bytes_view_v1>,
    ask: Vec<raw::metask_agentcore_bytes_view_v1>,
    deny: Vec<raw::metask_agentcore_bytes_view_v1>,
}

impl RuleViews {
    fn new(rules: &super::PermissionRules) -> Self {
        Self {
            allow: rules.allow.iter().map(|r| view(r)).collect(),
            ask: rules.ask.iter().map(|r| view(r)).collect(),
            deny: rules.deny.iter().map(|r| view(r)).collect(),
        }
    }

    fn set(&self) -> raw::metask_agentcore_permission_rule_set_v1 {
        let ptr_of = |v: &Vec<raw::metask_agentcore_bytes_view_v1>| {
            if v.is_empty() {
                ptr::null()
            } else {
                v.as_ptr()
            }
        };
        let mut set: raw::metask_agentcore_permission_rule_set_v1 = unsafe { std::mem::zeroed() };
        set.struct_size = size_of::<raw::metask_agentcore_permission_rule_set_v1>() as u32;
        set.allow = ptr_of(&self.allow);
        set.allow_count = self.allow.len() as u64;
        set.ask = ptr_of(&self.ask);
        set.ask_count = self.ask.len() as u64;
        set.deny = ptr_of(&self.deny);
        set.deny_count = self.deny.len() as u64;
        set
    }
}

impl RealKernel {
    fn read_session(&mut self, id: &str) -> Vec<SavedMessage> {
        let mut messages = self.read_pages(id);
        super::event::show_skill_calls(&mut messages);
        messages
    }

    fn read_pages(&mut self, id: &str) -> Vec<SavedMessage> {
        let Some(call) = self.api.transcript().read_messages() else {
            return Vec::new();
        };
        let cwd = self.config.workspace_root.display().to_string();
        let mut messages = Vec::new();
        let mut offset = 0usize;
        loop {
            let request = serde_json::json!({
                "cwd": cwd,
                "session_id": id,
                "offset": offset,
                "limit": SAVED_PAGE,
            })
            .to_string();
            let mut out = self.api.owned_buffer();
            let mut error = self.api.owned_buffer();
            let status = unsafe {
                call(
                    self.runtime.raw,
                    view(&request),
                    out.as_mut_ptr(),
                    error.as_mut_ptr(),
                )
            };
            if status != raw::METASK_AGENTCORE_STATUS_OK {
                return messages;
            }
            let Ok(page) = serde_json::from_str::<SavedPage>(&buffer_text(&out)) else {
                return messages;
            };
            messages.extend(page.messages);
            match page.next_offset {
                Some(next) if next > offset => offset = next,
                _ => return messages,
            }
        }
    }

    fn runtime_json(
        &self,
        call: unsafe extern "C" fn(
            *mut raw::metask_agentcore_runtime,
            raw::metask_agentcore_bytes_view_v1,
            *mut raw::metask_agentcore_owned_bytes_v1,
            *mut raw::metask_agentcore_owned_bytes_v1,
        ) -> u32,
        request: &str,
    ) -> Result<String, KernelError> {
        let mut out = self.api.owned_buffer();
        let mut error = self.api.owned_buffer();
        let status = unsafe {
            call(
                self.runtime.raw,
                view(request),
                out.as_mut_ptr(),
                error.as_mut_ptr(),
            )
        };
        answered(status, &out, &error)
    }

    fn resolve_session(
        &self,
        query: &str,
        latest: bool,
        include_archived: bool,
    ) -> Result<crate::app::sessions::SessionEntry, KernelError> {
        if sys::ABI_REVISION < 37 {
            let full_id = query.len() == 24
                && query
                    .bytes()
                    .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
            if latest || !full_id {
                return Err(Self::unsupported("resolving --resume by title"));
            }
            return Ok(crate::app::sessions::SessionEntry {
                session_id: query.to_string(),
                ..Default::default()
            });
        }
        let call = self
            .api
            .transcript()
            .resolve_session_id()
            .ok_or_else(|| Self::missing("resolve_session_id"))?;
        let request = serde_json::json!({
            "cwd": self.config.workspace_root.display().to_string(),
            "query": query,
            "latest": latest,
            "include_archived": include_archived,
        })
        .to_string();
        let json = self.runtime_json(call, &request)?;
        serde_json::from_str::<crate::app::sessions::SessionEntry>(&json).map_err(|e| KernelError {
            status: raw::METASK_AGENTCORE_STATUS_INTERNAL_ERROR,
            detail: format!("invalid resolve_session_id response: {e}"),
        })
    }

    fn list_sessions(&self, q: &super::SessionListQuery) -> Result<super::Reply, KernelError> {
        let call = self
            .api
            .transcript()
            .list_sessions()
            .ok_or_else(|| Self::missing("list_sessions"))?;
        let cwd = self.config.workspace_root.display().to_string();
        let request = if sys::ABI_REVISION < 37 {
            serde_json::json!({ "cwd": cwd })
        } else {
            serde_json::json!({
                "cwd": cwd,
                "query": q.query,
                "match_mode": "picker",
                "source": q.source,
                "sort": q.sort,
                "include_archived": q.include_archived,
            })
        };
        self.runtime_json(call, &request.to_string())
            .map(super::Reply::Json)
    }

    fn unsupported(what: &str) -> KernelError {
        KernelError {
            status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
            detail: format!(
                "Unsupported: {what} needs AgentCore ABI revision 37 or newer; this kernel has revision {}",
                sys::ABI_REVISION
            ),
        }
    }

    fn missing(slot: &str) -> KernelError {
        KernelError {
            status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
            detail: format!("{slot} slot missing"),
        }
    }

    fn dispatch_call(&mut self, call: &super::Call) -> Result<super::Reply, KernelError> {
        use super::Call;
        use super::Reply;
        match call {
            Call::Conversation => {
                let id = if self.persisted {
                    self.session_id()
                } else {
                    None
                };
                Ok(Reply::Messages(match id {
                    Some(id) => self.read_session(&id),
                    None => Vec::new(),
                }))
            }
            Call::Compact => self.start_compact().map(|()| Reply::Done),
            Call::Retry => {
                if self.is_unbound() {
                    return Err(KernelError {
                        status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
                        detail: self.unbound_refusal().to_string(),
                    });
                }
                let call = self
                    .api
                    .session_control()
                    .rollback_for_retry()
                    .ok_or_else(|| Self::missing("rollback_for_retry"))?;
                let mut out = self.api.owned_buffer();
                let mut error = self.api.owned_buffer();
                let status = unsafe {
                    call(
                        self.session,
                        view("{}"),
                        out.as_mut_ptr(),
                        error.as_mut_ptr(),
                    )
                };
                check(status, &error)?;
                self.start_run(
                    raw::METASK_AGENTCORE_RUN_INPUT_CONTINUE_HISTORY,
                    "",
                    RunSource::Macro,
                )
                .map_err(|detail| KernelError {
                    status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
                    detail,
                })?;
                Ok(Reply::Done)
            }
            Call::Rewind(position) => {
                let call = self
                    .api
                    .session_control()
                    .rewind_to_user_message()
                    .ok_or_else(|| Self::missing("rewind_to_user_message"))?;
                let mut error = self.api.owned_buffer();
                let status = unsafe { call(self.session, *position, error.as_mut_ptr()) };
                check(status, &error)?;
                Ok(Reply::Done)
            }
            Call::ListSessions => self.list_sessions(&super::SessionListQuery::default()),
            Call::ListSessionsQuery(q) => self.list_sessions(q),
            Call::ResolveSession {
                query,
                latest,
                include_archived,
            } => {
                let call = self
                    .api
                    .transcript()
                    .resolve_session_id()
                    .ok_or_else(|| Self::missing("resolve_session_id"))?;
                let request = serde_json::json!({
                    "cwd": self.config.workspace_root.display().to_string(),
                    "query": query,
                    "latest": latest,
                    "include_archived": include_archived,
                });
                self.runtime_json(call, &request.to_string())
                    .map(Reply::Json)
            }
            Call::RenameSession {
                session_id,
                custom_title,
            } => {
                if self.owns(session_id) {
                    let call = sys::session_control_rename(self.api.session_control())
                        .ok_or_else(|| Self::unsupported("renaming the open session"))?;
                    let request = serde_json::json!({
                        "custom_title": custom_title,
                    });
                    self.session_json(call, &request.to_string())
                        .map(Reply::Json)
                } else {
                    let call = sys::transcript_rename(self.api.transcript())
                        .ok_or_else(|| Self::unsupported("renaming a saved session"))?;
                    let request = serde_json::json!({
                        "cwd": self.config.workspace_root.display().to_string(),
                        "session_id": session_id,
                        "custom_title": custom_title,
                    });
                    self.runtime_json(call, &request.to_string())
                        .map(Reply::Json)
                }
            }
            Call::Resume(id) => {
                if self.session_id().as_deref() == Some(id.as_str()) && self.persisted {
                    return Ok(Reply::Messages(self.read_session(id)));
                }
                self.join_session_job();
                self.join_interview();
                self.stop_compaction();
                self.stop_shell();
                self.save_goal_before_leaving();
                let created = self.create_session(Some(id), None);
                let (fresh, journal) = match created {
                    Ok(created) => created,
                    Err(err) => return Err(self.explain_refusal(id, err)),
                };
                self.replace_with_prepared(fresh, Self::prepare_session)?;
                self.entered(journal, id);
                self.offer_session();
                Ok(Reply::Messages(self.read_session(id)))
            }
            Call::Goal(goal) => self.goal(goal),
            Call::RunSkill(run) => {
                self.start_run_with(
                    raw::METASK_AGENTCORE_RUN_INPUT_SKILL,
                    "",
                    Some(run.clone()),
                    RunSource::Skill,
                )
                .map_err(|detail| KernelError {
                    status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
                    detail,
                })?;
                Ok(Reply::Done)
            }
            Call::TeamworkInterview(request) => {
                self.start_interview(request)
                    .map_err(|detail| KernelError {
                        status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
                        detail,
                    })?;
                Ok(Reply::Done)
            }
            Call::Json(slot, request) => self.slot_json(*slot, request).map(Reply::Json),
            Call::GoalContinue => {
                self.start_run(
                    raw::METASK_AGENTCORE_RUN_INPUT_GOAL_CONTINUATION,
                    "",
                    RunSource::Macro,
                )
                .map_err(|detail| KernelError {
                    status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
                    detail,
                })?;
                Ok(Reply::Done)
            }
        }
    }

    fn session_query(
        &self,
        call: unsafe extern "C" fn(
            *mut raw::metask_agentcore_session,
            *mut raw::metask_agentcore_owned_bytes_v1,
            *mut raw::metask_agentcore_owned_bytes_v1,
        ) -> u32,
    ) -> Result<String, KernelError> {
        let mut out = self.api.owned_buffer();
        let mut error = self.api.owned_buffer();
        let status = unsafe { call(self.session, out.as_mut_ptr(), error.as_mut_ptr()) };
        check(status, &error)?;
        Ok(buffer_text(&out))
    }

    fn runtime_query(
        &self,
        call: unsafe extern "C" fn(
            *mut raw::metask_agentcore_runtime,
            *mut raw::metask_agentcore_owned_bytes_v1,
            *mut raw::metask_agentcore_owned_bytes_v1,
        ) -> u32,
    ) -> Result<String, KernelError> {
        let mut out = self.api.owned_buffer();
        let mut error = self.api.owned_buffer();
        let status = unsafe { call(self.runtime.raw, out.as_mut_ptr(), error.as_mut_ptr()) };
        check(status, &error)?;
        Ok(buffer_text(&out))
    }

    fn session_json(
        &self,
        call: unsafe extern "C" fn(
            *mut raw::metask_agentcore_session,
            raw::metask_agentcore_bytes_view_v1,
            *mut raw::metask_agentcore_owned_bytes_v1,
            *mut raw::metask_agentcore_owned_bytes_v1,
        ) -> u32,
        request: &str,
    ) -> Result<String, KernelError> {
        let mut out = self.api.owned_buffer();
        let mut error = self.api.owned_buffer();
        let status = unsafe {
            call(
                self.session,
                view(request),
                out.as_mut_ptr(),
                error.as_mut_ptr(),
            )
        };
        answered(status, &out, &error)
    }

    fn slot_json(&mut self, slot: super::Slot, request: &str) -> Result<String, KernelError> {
        use super::Slot;
        if matches!(slot, Slot::AuthLogout | Slot::LoginComplete) {
            self.settle_refresh();
        }
        let control = self.api.session_control();
        match slot {
            Slot::Describe => self.session_query(
                control
                    .describe()
                    .ok_or_else(|| Self::missing("describe"))?,
            ),
            Slot::SetReasoningEffort => {
                let out = self.session_json(
                    control
                        .set_reasoning_effort()
                        .ok_or_else(|| Self::missing("set_reasoning_effort"))?,
                    request,
                )?;
                if let Some(route) = self.config.route.as_mut()
                    && let Ok(value) = serde_json::from_str::<serde_json::Value>(&out)
                {
                    route.effort = value["reasoning_effort"]
                        .as_str()
                        .filter(|s| !s.is_empty())
                        .map(str::to_string);
                }
                Ok(out)
            }
            Slot::SetAdditionalDirectories => {
                let out = self.session_json(
                    control
                        .set_additional_directories()
                        .ok_or_else(|| Self::missing("set_additional_directories"))?,
                    request,
                )?;
                if let Ok(value) = serde_json::from_str::<serde_json::Value>(&out)
                    && let Some(dirs) = value["directories"].as_array()
                {
                    self.config.additional_dirs = dirs
                        .iter()
                        .filter_map(|v| v.as_str().map(str::to_string))
                        .collect();
                }
                Ok(out)
            }
            Slot::ReloadHooks => {
                if self.is_running()
                    && let Some(cached) = &self.hooks
                {
                    return match cached {
                        Ok(report) => Ok(report.clone()),
                        Err(detail) => Err(KernelError {
                            status: raw::METASK_AGENTCORE_STATUS_CORE_ERROR,
                            detail: detail.clone(),
                        }),
                    };
                }
                let result = self.session_json(
                    control
                        .reload_hooks()
                        .ok_or_else(|| Self::missing("reload_hooks"))?,
                    request,
                );
                self.hooks = Some(result.as_ref().cloned().map_err(|e| e.to_string()));
                result
            }
            Slot::Agents => self.runtime_json(
                self.api
                    .agents()
                    .list()
                    .ok_or_else(|| Self::missing("agents list"))?,
                request,
            ),
            Slot::McpDescribe => self.runtime_query(
                self.api
                    .mcp()
                    .describe()
                    .ok_or_else(|| Self::missing("mcp describe"))?,
            ),
            Slot::McpConfiguration => self.runtime_json(
                self.api
                    .mcp()
                    .list_configuration()
                    .ok_or_else(|| Self::missing("mcp list_configuration"))?,
                request,
            ),
            Slot::McpConnect => self.runtime_json(
                self.api
                    .mcp()
                    .connect_configured()
                    .ok_or_else(|| Self::missing("mcp connect_configured"))?,
                request,
            ),
            Slot::AuthStatus => self.runtime_query(
                self.api
                    .auth()
                    .status()
                    .ok_or_else(|| Self::missing("auth status"))?,
            ),
            Slot::AuthLogout => self.runtime_json(
                self.api
                    .auth()
                    .logout()
                    .ok_or_else(|| Self::missing("auth logout"))?,
                request,
            ),
            Slot::Providers => self.runtime_query(
                self.api
                    .provider()
                    .list()
                    .ok_or_else(|| Self::missing("provider list"))?,
            ),
            Slot::KgStatus => self.runtime_json(
                self.api
                    .kg()
                    .status()
                    .ok_or_else(|| Self::missing("kg status"))?,
                request,
            ),
            Slot::KgPlan => self.runtime_json(
                self.api
                    .kg()
                    .plan_view()
                    .ok_or_else(|| Self::missing("kg plan_view"))?,
                request,
            ),
            Slot::KgSync => self.runtime_json(
                self.api
                    .kg()
                    .sync()
                    .ok_or_else(|| Self::missing("kg sync"))?,
                request,
            ),
            Slot::SkillCatalog => self.skill_catalog(request),
            Slot::SkillBind => self.bind_skills(request),
            Slot::TeamworkSnapshot => self.runtime_json(
                self.api
                    .teamwork()
                    .snapshot()
                    .ok_or_else(|| Self::missing("teamwork snapshot"))?,
                request,
            ),
            Slot::TeamworkPrepare => self.session_json(
                self.api
                    .teamwork()
                    .prepare()
                    .ok_or_else(|| Self::missing("teamwork prepare"))?,
                request,
            ),
            Slot::TeamworkStart if self.is_unbound() => Err(KernelError {
                status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
                detail: self.unbound_refusal().to_string(),
            }),
            Slot::TeamworkStart => self.session_json(
                self.api
                    .teamwork()
                    .start()
                    .ok_or_else(|| Self::missing("teamwork start"))?,
                request,
            ),
            Slot::TeamworkInterview => Err(Self::missing("teamwork interview")),
            Slot::SkillOverrides => self.runtime_json(
                self.api
                    .skill()
                    .set_overrides()
                    .ok_or_else(|| Self::missing("skill set_overrides"))?,
                request,
            ),
            Slot::Offers => self.runtime_json(
                self.api
                    .models()
                    .list_offers()
                    .ok_or_else(|| Self::missing("models list_offers"))?,
                request,
            ),
            Slot::ResolveSelection => self.runtime_json(
                self.api
                    .models()
                    .resolve_selection()
                    .ok_or_else(|| Self::missing("models resolve_selection"))?,
                request,
            ),
            Slot::ProviderSetDefault => self.runtime_json(
                self.api
                    .provider()
                    .set_default()
                    .ok_or_else(|| Self::missing("provider set_default"))?,
                request,
            ),
            Slot::LoginBegin => self.login_begin(request),
            Slot::LoginPoll => {
                let call = self
                    .api
                    .auth()
                    .poll_login()
                    .ok_or_else(|| Self::missing("auth poll_login"))?;
                let login = self.active_login()?;
                let mut out = self.api.owned_buffer();
                let mut error = self.api.owned_buffer();
                let status = unsafe { call(login, out.as_mut_ptr(), error.as_mut_ptr()) };
                check(status, &error)?;
                Ok(buffer_text(&out))
            }
            Slot::LoginSubmit => {
                let call = self
                    .api
                    .auth()
                    .submit_login_input()
                    .ok_or_else(|| Self::missing("auth submit_login_input"))?;
                let login = self.active_login()?;
                let mut error = self.api.owned_buffer();
                let status = unsafe { call(login, view(request), error.as_mut_ptr()) };
                check(status, &error)?;
                Ok("{}".to_string())
            }
            Slot::LoginComplete => {
                let call = self
                    .api
                    .auth()
                    .complete_login()
                    .ok_or_else(|| Self::missing("auth complete_login"))?;
                let login = self.active_login()?;
                let mut out = self.api.owned_buffer();
                let mut error = self.api.owned_buffer();
                let status =
                    unsafe { call(login, view(request), out.as_mut_ptr(), error.as_mut_ptr()) };
                check(status, &error)?;
                Ok(buffer_text(&out))
            }
            Slot::LoginCancel => {
                self.release_login();
                Ok("{}".to_string())
            }
            Slot::ProviderDescribe => self.runtime_json(
                self.api
                    .provider()
                    .describe()
                    .ok_or_else(|| Self::missing("provider describe"))?,
                request,
            ),
        }
    }

    fn active_login(&self) -> Result<*mut raw::metask_agentcore_login, KernelError> {
        if self.login.is_null() {
            return Err(KernelError {
                status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
                detail: "NoSignIn".to_string(),
            });
        }
        Ok(self.login)
    }

    fn release_login(&mut self) {
        if self.login.is_null() {
            return;
        }
        let login = std::mem::replace(&mut self.login, ptr::null_mut());
        if let Some(cancel) = self.api.auth().cancel_login() {
            let mut error = self.api.owned_buffer();
            unsafe { cancel(login, error.as_mut_ptr()) };
        }
        if let Some(release) = self.api.auth().release_login() {
            unsafe { release(login) };
        }
    }

    fn login_begin(&mut self, request: &str) -> Result<String, KernelError> {
        self.release_login();
        let begin = self
            .api
            .auth()
            .begin_login()
            .ok_or_else(|| Self::missing("auth begin_login"))?;
        let mut login: *mut raw::metask_agentcore_login = ptr::null_mut();
        let mut error = self.api.owned_buffer();
        let status = unsafe {
            begin(
                self.runtime.raw,
                view(request),
                &mut login,
                error.as_mut_ptr(),
            )
        };
        check(status, &error)?;
        if login.is_null() {
            return Err(Self::missing("login handle"));
        }
        self.login = login;
        Ok("{}".to_string())
    }

    fn skill_catalog(&mut self, request: &str) -> Result<String, KernelError> {
        self.with_skill_catalog(request, |_, _, _| Ok(()))
    }

    fn with_skill_catalog(
        &mut self,
        request: &str,
        then: impl FnOnce(
            &mut Self,
            *mut raw::metask_agentcore_skill_catalog,
            &str,
        ) -> Result<(), KernelError>,
    ) -> Result<String, KernelError> {
        let invalid = |detail: String| KernelError {
            status: raw::METASK_AGENTCORE_STATUS_INVALID_ARGUMENT,
            detail,
        };
        let query: SkillQuery =
            serde_json::from_str(request).map_err(|e| invalid(e.to_string()))?;
        let resolve = self
            .api
            .skill()
            .resolve_catalog()
            .ok_or_else(|| Self::missing("skill resolve_catalog"))?;
        let release = self
            .api
            .skill()
            .release_catalog()
            .ok_or_else(|| Self::missing("skill release_catalog"))?;
        let sources: Vec<raw::metask_agentcore_skill_source_v1> = query
            .sources
            .iter()
            .map(|source| raw::metask_agentcore_skill_source_v1 {
                struct_size: size_of::<raw::metask_agentcore_skill_source_v1>() as u32,
                scope_code: if source.workspace {
                    raw::METASK_AGENTCORE_SKILL_SOURCE_WORKSPACE
                } else {
                    raw::METASK_AGENTCORE_SKILL_SOURCE_USER
                },
                root: view(&source.root),
                source_instance_id: view(&source.id),
                priority: source.priority,
                reserved0: 0,
                skill_namespace: view(""),
            })
            .collect();
        let mut q: raw::metask_agentcore_skill_catalog_query_v1 = unsafe { std::mem::zeroed() };
        q.struct_size = size_of::<raw::metask_agentcore_skill_catalog_query_v1>() as u32;
        q.workspace_root = view(&query.workspace_root);
        q.workspace_home = view(&query.workspace_home);
        q.additional_sources = if sources.is_empty() {
            std::ptr::null()
        } else {
            sources.as_ptr()
        };
        q.additional_source_count = sources.len() as u64;
        q.default_user_source_priority = query.user_priority;
        q.default_workspace_source_priority = query.workspace_priority;
        let mut handle: *mut raw::metask_agentcore_skill_catalog = std::ptr::null_mut();
        let mut out = self.api.owned_buffer();
        let mut error = self.api.owned_buffer();
        let status = unsafe {
            resolve(
                self.runtime.raw,
                &q,
                &mut handle,
                out.as_mut_ptr(),
                error.as_mut_ptr(),
            )
        };
        let text = buffer_text(&out);
        let bound = if status == raw::METASK_AGENTCORE_STATUS_OK && !handle.is_null() {
            then(self, handle, &text)
        } else {
            Ok(())
        };
        if !handle.is_null() {
            let mut release_error = self.api.owned_buffer();
            unsafe { release(handle, release_error.as_mut_ptr()) };
        }
        check(status, &error)?;
        bound?;
        Ok(text)
    }

    fn rebind_skills(&mut self) {
        if let Some(request) = self.skill_query.clone() {
            let bound = self.bind_skills(&request).map_err(|e| e.to_string());
            self.rebound_skills = Some(bound);
        }
    }

    fn bind_skills(&mut self, request: &str) -> Result<String, KernelError> {
        self.skill_query = Some(request.to_string());
        let bind = self
            .api
            .skill()
            .bind_policy()
            .ok_or_else(|| Self::missing("skill bind_policy"))?;
        let mut query: serde_json::Value = serde_json::from_str(request).unwrap_or_default();
        query["workspace_home"] = serde_json::Value::String(self.config.home_text());
        let query = query.to_string();
        let session = self.session;
        if session.is_null() {
            return self.skill_catalog(&query);
        }
        self.with_skill_catalog(&query, move |kernel, handle, json| {
            let catalog: serde_json::Value = serde_json::from_str(json).unwrap_or_default();
            let ids: Vec<String> = catalog["skills"]
                .as_array()
                .map(|skills| {
                    skills
                        .iter()
                        .filter_map(|s| s["skill_id"].as_str().map(str::to_string))
                        .collect()
                })
                .unwrap_or_default();
            let views: Vec<raw::metask_agentcore_bytes_view_v1> =
                ids.iter().map(|id| view(id)).collect();
            let mut policy: raw::metask_agentcore_skill_policy_v1 = unsafe { std::mem::zeroed() };
            policy.struct_size = size_of::<raw::metask_agentcore_skill_policy_v1>() as u32;
            policy.granted_skill_ids = if views.is_empty() {
                std::ptr::null()
            } else {
                views.as_ptr()
            };
            policy.granted_skill_id_count = views.len() as u64;
            let mut error = kernel.api.owned_buffer();
            let status = unsafe { bind(session, handle, &policy, error.as_mut_ptr()) };
            check(status, &error)
        })
    }

    fn settle_refresh(&mut self) {
        if let Some((_, handle)) = self.refresher.take() {
            let _ = handle.join();
        }
    }

    fn is_unbound(&self) -> bool {
        self.binding.as_ref().is_some_and(|b| b.unbound.is_some())
    }

    pub fn unbound_refusal(&self) -> &'static str {
        if self
            .binding
            .as_ref()
            .is_some_and(|b| b.model_choice_pending)
        {
            MODEL_UNCHOSEN_REFUSAL
        } else {
            UNBOUND_REFUSAL
        }
    }

    fn start_compact(&mut self) -> Result<(), KernelError> {
        if self.is_unbound() {
            return Err(KernelError {
                status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
                detail: self.unbound_refusal().to_string(),
            });
        }
        if self.is_running() {
            return Err(KernelError {
                status: raw::METASK_AGENTCORE_STATUS_BUSY,
                detail: status_name(raw::METASK_AGENTCORE_STATUS_BUSY),
            });
        }
        self.join_session_job();
        self.join_worker();
        self.join_interview();
        self.finish_compaction();
        self.finish_shell();
        let call = self
            .api
            .session_control()
            .compact()
            .ok_or_else(|| Self::missing("compact"))?;
        let messages = self
            .api
            .session_control()
            .describe()
            .and_then(|describe| self.session_query(describe).ok())
            .and_then(|text| serde_json::from_str::<serde_json::Value>(&text).ok())
            .and_then(|value| value["conversation"]["message_count"].as_u64())
            .unwrap_or(0);
        self.session_changes();
        let compact_id = self.next_run;
        self.next_run += 1;
        self.running.store(true, Ordering::SeqCst);
        let api = Shared(self.api);
        let session = Shared(self.session);
        let bridge = self.bridge.clone();
        let running = self.running.clone();
        let spawned = std::thread::Builder::new()
            .name(format!("agentcore-compact-{compact_id}"))
            .stack_size(RUN_STACK_BYTES)
            .spawn(move || {
                let api = api;
                let session = session;
                let mut result: raw::metask_agentcore_compact_result_v1 =
                    unsafe { std::mem::zeroed() };
                result.struct_size = size_of::<raw::metask_agentcore_compact_result_v1>() as u32;
                let mut error = api.0.owned_buffer();
                let status =
                    unsafe { call(session.0, compact_id, &mut result, error.as_mut_ptr()) };
                let warning = if status == raw::METASK_AGENTCORE_STATUS_OK {
                    note_save_outcome(
                        &bridge.unsaved_save,
                        result.transcript_outcome_code,
                        result.transcript_error_code,
                    );
                    unsaved_compaction(result.transcript_outcome_code, result.transcript_error_code)
                } else {
                    None
                };
                let outcome = check(status, &error)
                    .map(|()| compact_report(&result, messages, buffer_text(&error)))
                    .map_err(|err| err.to_string());
                let succeeded = outcome.is_ok();
                running.store(false, Ordering::SeqCst);
                if let Some(warning) = warning {
                    (bridge.sink)(KernelMsg::Warning(warning));
                }
                (bridge.sink)(KernelMsg::Compacted(outcome));
                succeeded
            });
        match spawned {
            Ok(handle) => {
                self.compaction = Some(Compaction {
                    id: compact_id,
                    handle,
                });
                Ok(())
            }
            Err(err) => {
                self.running.store(false, Ordering::SeqCst);
                Err(KernelError {
                    status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
                    detail: err.to_string(),
                })
            }
        }
    }

    fn compaction_active(&self) -> bool {
        self.compaction
            .as_ref()
            .is_some_and(|job| !job.handle.is_finished())
    }

    fn abort_compaction(&mut self) {
        let Some(job) = self.compaction.as_ref() else {
            return;
        };
        let Some(abort) = self.api.session_control().abort_compact() else {
            return;
        };
        loop {
            let mut diagnostic = self.api.owned_buffer();
            let status = unsafe { abort(self.session, job.id, diagnostic.as_mut_ptr()) };
            let not_yet_compacting = status == raw::METASK_AGENTCORE_STATUS_INVALID_ARGUMENT
                || status == raw::METASK_AGENTCORE_STATUS_INVALID_STATE;
            if !not_yet_compacting || job.handle.is_finished() {
                return;
            }
            std::thread::sleep(COMPACT_ABORT_RETRY);
        }
    }

    fn finish_compaction(&mut self) {
        let Some(job) = self.compaction.take() else {
            return;
        };
        if job.handle.join().unwrap_or(false) {
            self.persisted = true;
            self.persist_current_goal();
        }
    }

    fn stop_compaction(&mut self) {
        if self.compaction_active() {
            self.abort_compaction();
        }
        self.finish_compaction();
    }

    fn shell_active(&self) -> bool {
        self.shell
            .as_ref()
            .is_some_and(|job| !job.handle.is_finished())
    }

    fn abort_shell(&mut self) {
        let Some(job) = self.shell.as_ref() else {
            return;
        };
        let Some(abort) = self.api.session().abort_shell() else {
            return;
        };
        loop {
            let mut diagnostic = self.api.owned_buffer();
            let status = unsafe { abort(self.session, job.id, diagnostic.as_mut_ptr()) };
            let not_yet_running = status == raw::METASK_AGENTCORE_STATUS_INVALID_STATE;
            if !not_yet_running || job.handle.is_finished() {
                return;
            }
            std::thread::sleep(SHELL_ABORT_RETRY);
        }
    }

    fn finish_shell(&mut self) {
        let Some(job) = self.shell.take() else {
            return;
        };
        if job.handle.join().unwrap_or(false) {
            self.persisted = true;
            self.persist_current_goal();
        }
    }

    fn stop_shell(&mut self) {
        if self.shell_active() {
            self.abort_shell();
        }
        self.finish_shell();
    }

    fn goal(&mut self, goal: &super::GoalCall) -> Result<super::Reply, KernelError> {
        use super::GoalAction;
        use super::GoalCall;
        self.join_session_job();
        let api = self.api.goal();
        let mut error = self.api.owned_buffer();
        match goal {
            GoalCall::Get => {}
            GoalCall::Set(objective) => {
                let set_fn = api.set().ok_or_else(|| Self::missing("goal set"))?;
                let mut set: raw::metask_agentcore_goal_set_v1 = unsafe { std::mem::zeroed() };
                set.struct_size = size_of::<raw::metask_agentcore_goal_set_v1>() as u32;
                set.objective = view(objective);
                let status = unsafe { set_fn(self.session, &set, error.as_mut_ptr()) };
                check(status, &error)?;
                self.goal_cleared = false;
            }
            GoalCall::Edit(_) | GoalCall::Budget(_) | GoalCall::Action(_) => {
                let update_fn = api.update().ok_or_else(|| Self::missing("goal update"))?;
                let mut update: raw::metask_agentcore_goal_update_v1 =
                    unsafe { std::mem::zeroed() };
                update.struct_size = size_of::<raw::metask_agentcore_goal_update_v1>() as u32;
                let objective;
                match goal {
                    GoalCall::Edit(text) => {
                        objective = text.clone();
                        update.fields = raw::METASK_AGENTCORE_GOAL_FIELD_OBJECTIVE;
                        update.objective = view(&objective);
                    }
                    GoalCall::Budget(budget) => {
                        update.fields = raw::METASK_AGENTCORE_GOAL_FIELD_TOKEN_BUDGET;
                        update.token_budget = budget.unwrap_or(0);
                    }
                    GoalCall::Action(action) => {
                        update.fields = raw::METASK_AGENTCORE_GOAL_FIELD_ACTION;
                        update.action_code = match action {
                            GoalAction::Pause => raw::METASK_AGENTCORE_GOAL_ACTION_PAUSE,
                            GoalAction::Activate => raw::METASK_AGENTCORE_GOAL_ACTION_ACTIVATE,
                            GoalAction::Complete => raw::METASK_AGENTCORE_GOAL_ACTION_COMPLETE,
                            GoalAction::Block => raw::METASK_AGENTCORE_GOAL_ACTION_BLOCK,
                        };
                    }
                    _ => {}
                }
                let status = unsafe { update_fn(self.session, &update, error.as_mut_ptr()) };
                check(status, &error)?;
            }
            GoalCall::Clear => {
                let clear_fn = api.clear().ok_or_else(|| Self::missing("goal clear"))?;
                let status = unsafe { clear_fn(self.session, error.as_mut_ptr()) };
                check(status, &error)?;
                self.goal_cleared = true;
            }
        }
        let get_fn = api.get().ok_or_else(|| Self::missing("goal get"))?;
        let mut out = self.api.owned_buffer();
        let mut error = self.api.owned_buffer();
        let status = unsafe { get_fn(self.session, out.as_mut_ptr(), error.as_mut_ptr()) };
        check(status, &error)?;
        let json = buffer_text(&out);
        if !matches!(goal, GoalCall::Get) {
            let saved = self.sync_goal_file(&json);
            if saved.is_ok() {
                self.session_changes();
            }
            match saved {
                Ok(true) => self.anchor_goal(None),
                Ok(false) => {}
                Err(why) if self.shares() => {
                    return Ok(super::Reply::GoalUnsaved { json, why });
                }
                Err(why) => crate::term::console_log::record(|| {
                    format!("the goal could not be saved: {why}")
                }),
            }
        }
        Ok(super::Reply::Json(json))
    }

    fn sync_goal_file(&mut self, document_json: &str) -> Result<bool, String> {
        if self.session.is_null()
            || !self.persisted
            || !self.config.persist_transcript
            || !self.journal.run_control()
        {
            return Ok(false);
        }
        let Some(id) = resolve_session_id(self.api, self.session, &self.bridge) else {
            return Ok(false);
        };
        let Some(session_dir) = self.library().dir_while_open(&id) else {
            return Ok(false);
        };
        let saved = write_goal_document(&session_dir, document_json, self.goal_cleared);
        self.goal_saved(saved.is_ok());
        saved.map_err(|e| e.to_string())
    }

    fn save_current_goal(&mut self) -> Result<(), String> {
        if self.session.is_null()
            || self.holds_anchor()
            || !self.persisted
            || !self.config.persist_transcript
            || !self.journal.run_control()
        {
            return Ok(());
        }
        let Some(get_fn) = self.api.goal().get() else {
            return Ok(());
        };
        let mut out = self.api.owned_buffer();
        let mut error = self.api.owned_buffer();
        let status = unsafe { get_fn(self.session, out.as_mut_ptr(), error.as_mut_ptr()) };
        if status != raw::METASK_AGENTCORE_STATUS_OK {
            return Ok(());
        }
        if self.sync_goal_file(&buffer_text(&out))? {
            self.anchor_goal(None);
        }
        Ok(())
    }

    fn persist_current_goal(&mut self) {
        if let Err(why) = self.save_current_goal() {
            crate::term::console_log::record(|| format!("the goal could not be saved: {why}"));
        }
    }

    fn save_goal_before_leaving(&mut self) {
        if let Err(why) = self.save_current_goal() {
            (self.bridge.sink)(KernelMsg::Warning(crate::app::share_text::goal_unsaved(
                &why,
            )));
        }
    }
}

fn running_jobs(jobs: &serde_json::Value) -> Vec<serde_json::Value> {
    ["shell", "agent"]
        .into_iter()
        .flat_map(|kind| {
            jobs[kind]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|job| job["status"].as_str() == Some("running"))
                .filter_map(|job| {
                    job["id"]
                        .as_str()
                        .map(str::to_string)
                        .or_else(|| job["id"].as_u64().map(|n| n.to_string()))
                })
                .map(move |id| serde_json::json!({ "kind": kind, "id": id }))
        })
        .collect()
}

struct Opener {
    library: sharing::Library,
    config: RealConfig,
    bridge: Arc<Bridge>,
    unbound: bool,
}

impl Opener {
    fn create(
        &self,
        saved: Option<&str>,
        fresh: Option<&str>,
        gate: SyncGate,
    ) -> Result<(*mut raw::metask_agentcore_session, RunJournal), KernelError> {
        let cfg = &self.config;
        let api = self.library.api.0;
        let journal = RunJournal::for_session(self.unbound, saved.is_some());
        let workspace = cfg.workspace_root.display().to_string();
        let selected = cfg.selected();
        let tool_views: Vec<_> = selected.iter().map(|t| view(t)).collect();
        let mode =
            sys::permission_mode_code(crate::app::reports::canonical_mode(&cfg.permission_mode))
                .ok_or(KernelError {
                    status: raw::METASK_AGENTCORE_STATUS_INVALID_ARGUMENT,
                    detail: format!("unknown permission mode {}", cfg.permission_mode),
                })?;
        let key = match &cfg.route {
            Some(route) => route.key.expose(),
            None if cfg.api_key.is_empty() => UNBOUND_KEY,
            None => cfg.api_key.expose(),
        };
        let mut host: raw::metask_agentcore_session_host_config_v1 = unsafe { std::mem::zeroed() };
        host.struct_size = size_of::<raw::metask_agentcore_session_host_config_v1>() as u32;
        host.provider_kind_code = cfg
            .route
            .as_ref()
            .map_or(cfg.provider.code(), |r| r.provider_kind_code());
        host.protocol_kind_code = cfg.route.as_ref().map_or(0, |r| r.protocol_kind_code());
        host.permission_mode_code = mode;
        host.shell_policy_code = cfg.shell.code();
        host.api_key = view(key);
        host.base_url = view(session_base_url(
            cfg.route.as_ref().map(|r| r.base_url.as_str()),
            &cfg.base_url,
        ));
        host.workspace_root = view(&workspace);
        let home = cfg.home_text();
        host.workspace_home = view(&home);
        host.run_journal_mode_code = match journal {
            RunJournal::DurableWorkspace => raw::METASK_AGENTCORE_RUN_JOURNAL_DURABLE_WORKSPACE,
            RunJournal::Ephemeral => raw::METASK_AGENTCORE_RUN_JOURNAL_EPHEMERAL,
        };
        host.allowed_tools = if tool_views.is_empty() {
            ptr::null()
        } else {
            tool_views.as_ptr()
        };
        host.allowed_tool_count = tool_views.len() as u64;
        let rule_views = RuleViews::new(&cfg.permission_rules);
        let rule_set = rule_views.set();
        let has_rules = !cfg.permission_rules.allow.is_empty()
            || !cfg.permission_rules.ask.is_empty()
            || !cfg.permission_rules.deny.is_empty();
        host.permission_rules = if has_rules { &rule_set } else { ptr::null() };
        let mut create: raw::metask_agentcore_session_create_config_v1 =
            unsafe { std::mem::zeroed() };
        create.struct_size = size_of::<raw::metask_agentcore_session_create_config_v1>() as u32;
        create.host = &host;
        let model = match &cfg.route {
            Some(route) => route.model.as_str(),
            None if cfg.model.is_empty() => UNBOUND_MODEL,
            None => cfg.model.as_str(),
        };
        create.model = view(model);
        let fresh = fresh.filter(|_| journal.run_control());
        create.persist_transcript = u32::from(cfg.persist_transcript && journal.run_control());
        if create.persist_transcript == 1 {
            sys::request_auto_title(&mut create);
        }
        if gate == SyncGate::Shut && !sys::shut_sync_gate(&mut create) {
            return Err(RealKernel::unsupported("opening a shared session"));
        }
        create.saved_session_id = view(saved.unwrap_or(""));
        create.new_session_id = view(fresh.unwrap_or(""));
        create.run_control_flags = if journal.run_control() {
            raw::METASK_AGENTCORE_RUN_CONTROL_ALL
        } else {
            0
        };
        let mut callbacks: raw::metask_agentcore_session_callbacks_v1 =
            unsafe { std::mem::zeroed() };
        callbacks.struct_size = size_of::<raw::metask_agentcore_session_callbacks_v1>() as u32;
        callbacks.ctx = Arc::as_ptr(&self.bridge) as *mut c_void;
        callbacks.on_event = Some(on_event);
        callbacks.on_ui_request = Some(on_ui_request);
        callbacks.release_response = Some(release_response);
        callbacks.flags = raw::METASK_AGENTCORE_CALLBACK_FLAG_EXTENDED_EVENTS;
        callbacks.on_pending_input = Some(on_pending_input);
        let initial_goal = match saved {
            Some(id) if cfg.persist_transcript && journal.run_control() => {
                self.load_goal_document(id)
            }
            _ => None,
        };
        let mut session = ptr::null_mut();
        let mut diagnostic = api.owned_buffer();
        let mut initialized = false;
        if let Some(goal_json) = initial_goal
            && let Some(init_fn) = api.session_control().initialize()
        {
            let mut initial: raw::metask_agentcore_session_initialize_config_v1 =
                unsafe { std::mem::zeroed() };
            initial.struct_size =
                size_of::<raw::metask_agentcore_session_initialize_config_v1>() as u32;
            initial.create_config = &create;
            initial.initial_goal_json = view(&goal_json);
            let mut report = api.owned_buffer();
            let status = unsafe {
                init_fn(
                    self.library.runtime.0,
                    &initial,
                    &callbacks,
                    &mut session,
                    report.as_mut_ptr(),
                    diagnostic.as_mut_ptr(),
                )
            };
            if status == raw::METASK_AGENTCORE_STATUS_OK {
                initialized = true;
            } else if status == raw::METASK_AGENTCORE_STATUS_INVALID_ARGUMENT {
                let detail = buffer_text(&diagnostic);
                crate::term::console_log::record(|| {
                    format!("ignoring rejected goal.json during resume: {detail}")
                });
                diagnostic = api.owned_buffer();
            } else {
                check(status, &diagnostic)?;
            }
        }
        if !initialized {
            let create_fn = api.session().create().ok_or(KernelError {
                status: raw::METASK_AGENTCORE_STATUS_INVALID_STATE,
                detail: "session create slot missing".into(),
            })?;
            let status = unsafe {
                create_fn(
                    self.library.runtime.0,
                    &create,
                    &callbacks,
                    &mut session,
                    diagnostic.as_mut_ptr(),
                )
            };
            check(status, &diagnostic)?;
        }
        Ok((session, journal))
    }

    fn load_goal_document(&self, id: &str) -> Option<String> {
        if !valid_session_id(id) {
            return None;
        }
        let Some((dir, read)) = self.library.read_where_saved(id, |dir| {
            read_at_most(&dir.join(GOAL_FILE), MAX_GOAL_FILE_BYTES + 1)
        }) else {
            crate::term::console_log::record(|| {
                format!("the directory of session {id} was not found; its goal was not read")
            });
            return None;
        };
        let path = dir.join(GOAL_FILE);
        let bytes = match read {
            Ok(bytes) => bytes,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return None,
            Err(err) => {
                crate::term::console_log::record(|| {
                    format!("ignoring unreadable goal.json at {}: {err}", path.display())
                });
                return None;
            }
        };
        if bytes.len() as u64 > MAX_GOAL_FILE_BYTES {
            crate::term::console_log::record(|| {
                format!("ignoring oversized goal.json at {}", path.display())
            });
            return None;
        }
        if bytes.iter().all(u8::is_ascii_whitespace) {
            crate::term::console_log::record(|| {
                format!("ignoring empty goal.json at {}", path.display())
            });
            return None;
        }
        let value = match serde_json::from_slice::<serde_json::Value>(&bytes) {
            Ok(value) if value.is_object() => value,
            Ok(_) => {
                crate::term::console_log::record(|| {
                    format!("ignoring non-object goal.json at {}", path.display())
                });
                return None;
            }
            Err(err) => {
                crate::term::console_log::record(|| {
                    format!("ignoring malformed goal.json at {}: {err}", path.display())
                });
                return None;
            }
        };
        Some(serde_json::json!({ "goal": value }).to_string())
    }
}

fn resolve_session_id(
    api: sys::Api,
    session: *mut raw::metask_agentcore_session,
    bridge: &Bridge,
) -> Option<String> {
    if let Ok(slot) = bridge.session_id.lock()
        && let Some(id) = slot.clone()
    {
        return Some(id);
    }
    let id = described_session_id(api, session)?;
    if let Ok(mut slot) = bridge.session_id.lock() {
        *slot = Some(id.clone());
    }
    Some(id)
}

fn described_session_id(
    api: sys::Api,
    session: *mut raw::metask_agentcore_session,
) -> Option<String> {
    if session.is_null() {
        return None;
    }
    let describe = api.session_control().describe()?;
    let mut out = api.owned_buffer();
    let mut error = api.owned_buffer();
    let status = unsafe { describe(session, out.as_mut_ptr(), error.as_mut_ptr()) };
    if status != raw::METASK_AGENTCORE_STATUS_OK {
        return None;
    }
    let value: serde_json::Value = serde_json::from_str(&buffer_text(&out)).ok()?;
    value["session_id"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

const GOAL_FILE: &str = "goal.json";

fn read_at_most(path: &Path, limit: u64) -> std::io::Result<Vec<u8>> {
    use std::io::Read;
    crate::route::config_store::patiently(|| {
        let mut bytes = Vec::new();
        std::fs::File::open(path)?
            .take(limit)
            .read_to_end(&mut bytes)?;
        Ok(bytes)
    })
}

fn write_goal_document(
    session_dir: &Path,
    document_json: &str,
    allow_unlink: bool,
) -> std::io::Result<bool> {
    let path = session_dir.join(GOAL_FILE);
    let doc =
        serde_json::from_str::<serde_json::Value>(document_json).map_err(std::io::Error::other)?;
    match doc.get("goal") {
        Some(goal) if goal.is_object() => {
            if !session_dir.is_dir() {
                return Ok(false);
            }
            let mut encoded = serde_json::to_string(goal).map_err(std::io::Error::other)?;
            encoded.push('\n');
            write_private_file(&path, encoded.as_bytes())?;
            Ok(true)
        }
        Some(serde_json::Value::Null) if allow_unlink => {
            match crate::route::config_store::patiently(|| std::fs::remove_file(&path)) {
                Err(err) if err.kind() != std::io::ErrorKind::NotFound => Err(err),
                _ => Ok(false),
            }
        }
        _ => Ok(false),
    }
}

fn valid_session_id(id: &str) -> bool {
    id.len() == 24
        && id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn write_private_file(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut tmp_name = path.as_os_str().to_owned();
    tmp_name.push(format!(".{}.tmp", std::process::id()));
    let tmp = PathBuf::from(tmp_name);
    let _ = std::fs::remove_file(&tmp);
    let written = (|| {
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        crate::route::config_store::rename_patiently(&tmp, path)
    })();
    if let Err(err) = written {
        let _ = std::fs::remove_file(&tmp);
        return Err(err);
    }
    #[cfg(unix)]
    if let Some(parent) = path.parent() {
        let _ = std::fs::File::open(parent).and_then(|dir| dir.sync_all());
    }
    Ok(())
}

#[derive(serde::Deserialize)]
struct SkillQuery {
    workspace_root: String,
    workspace_home: String,
    #[serde(default)]
    user_priority: i32,
    #[serde(default)]
    workspace_priority: i32,
    #[serde(default)]
    sources: Vec<SkillSourceSpec>,
}

#[derive(serde::Deserialize)]
struct SkillSourceSpec {
    root: String,
    id: String,
    workspace: bool,
    priority: i32,
}

impl crate::route::catalog::Catalog for RealKernel {
    fn providers(&mut self) -> Result<String, String> {
        let call = self
            .api
            .provider()
            .list()
            .ok_or_else(|| Self::missing("provider list").to_string())?;
        self.runtime_query(call).map_err(|e| e.to_string())
    }

    fn offers(&mut self, request: &str) -> Result<String, String> {
        let call = self
            .api
            .models()
            .list_offers()
            .ok_or_else(|| Self::missing("models list_offers").to_string())?;
        self.runtime_json(call, request).map_err(|e| e.to_string())
    }

    fn offers_within(
        &mut self,
        request: &str,
        timeout: std::time::Duration,
    ) -> Result<Option<String>, String> {
        self.settle_refresh();
        let call = self
            .api
            .models()
            .list_offers()
            .ok_or_else(|| Self::missing("models list_offers").to_string())?;
        let api = Shared(self.api);
        let runtime = Shared(self.runtime.raw);
        let sink = self.bridge.sink.clone();
        let ask = super::OffersAsk(self.offers_asked + 1);
        let request = request.to_string();
        let (tx, rx) = std::sync::mpsc::sync_channel::<Result<String, String>>(0);
        let handle = std::thread::Builder::new()
            .name("agentcore-offers-refresh".into())
            .stack_size(RUN_STACK_BYTES)
            .spawn(move || {
                let api = api;
                let runtime = runtime;
                let mut out = api.0.owned_buffer();
                let mut error = api.0.owned_buffer();
                let status = unsafe {
                    call(
                        runtime.0,
                        view(&request),
                        out.as_mut_ptr(),
                        error.as_mut_ptr(),
                    )
                };
                let listed = check(status, &error)
                    .map(|()| buffer_text(&out))
                    .map_err(|err| err.to_string());
                if let Err(std::sync::mpsc::SendError(listed)) = tx.send(listed) {
                    sink(KernelMsg::OffersRefreshed { ask, listed });
                }
            })
            .map_err(|err| err.to_string())?;
        self.offers_asked = ask.0;
        self.refresher = Some((ask, handle));
        match rx.recv_timeout(timeout) {
            Ok(res) => {
                drop(rx);
                self.settle_refresh();
                res.map(Some)
            }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                drop(rx);
                Ok(None)
            }
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                self.settle_refresh();
                Err("model list lookup thread ended unexpectedly".to_string())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_turn_that_was_not_saved_is_said_and_the_disk_is_named_where_it_may_be_full() {
        let failed = raw::METASK_AGENTCORE_TRANSCRIPT_OUTCOME_FAILED;
        for outcome in [
            raw::METASK_AGENTCORE_TRANSCRIPT_OUTCOME_NONE,
            raw::METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN,
        ] {
            assert_eq!(unsaved_turn(outcome, 0), None);
        }
        for error in [
            raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_NO_SPACE,
            raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_IO,
        ] {
            assert_eq!(
                unsaved_turn(failed, error).as_deref(),
                Some("This turn was not saved in the session. The disk may be full.")
            );
        }
        assert_eq!(
            unsaved_turn(
                failed,
                raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_PERMISSION_DENIED
            )
            .as_deref(),
            Some("This turn was not saved in the session: permission denied.")
        );
        assert_eq!(
            unsaved_turn(
                raw::METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN,
                raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_NO_SPACE
            )
            .as_deref(),
            Some(
                "This turn is saved in the session. The session's title and other details are not up to date yet. The disk may be full."
            )
        );
        assert_eq!(
            unsaved_compaction(
                failed,
                raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_PERMISSION_DENIED
            )
            .as_deref(),
            Some(
                "The compaction was not saved in the session: permission denied. metacodes will try again with the next save."
            )
        );
        assert_eq!(
            unsaved_compaction(failed, raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_NO_SPACE).as_deref(),
            Some(
                "The compaction was not saved in the session. The disk may be full. metacodes will try again with the next save."
            )
        );
        let flag = AtomicBool::new(false);
        note_save_outcome(
            &flag,
            failed,
            raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_NO_SPACE,
        );
        assert!(flag.load(Ordering::SeqCst));
        note_save_outcome(
            &flag,
            raw::METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN,
            raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_NONE,
        );
        assert!(!flag.load(Ordering::SeqCst));
        note_save_outcome(
            &flag,
            raw::METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN,
            raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_NO_SPACE,
        );
        assert!(flag.load(Ordering::SeqCst));
        note_save_outcome(
            &flag,
            raw::METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN,
            raw::METASK_AGENTCORE_TRANSCRIPT_ERROR_NONE,
        );
        assert!(!flag.load(Ordering::SeqCst));
    }

    #[test]
    fn only_a_notification_of_the_running_root_run_asks_to_follow_a_route_move() {
        let bridge = Bridge {
            sink: Arc::new(|_| {}),
            pending: Mutex::new(None),
            session_id: Mutex::new(None),
            aborting: AtomicBool::new(false),
            abandoned: Mutex::new(AbandonedNotice::default()),
            root_run: AtomicU64::new(0),
            moved_run: AtomicU64::new(0),
            unsaved_save: AtomicBool::new(false),
            queued_input: AtomicBool::new(false),
        };
        let deliver = |run_id: u64, json: &str| {
            let mut run: raw::metask_agentcore_run_context_v1 = unsafe { std::mem::zeroed() };
            run.struct_size = size_of::<raw::metask_agentcore_run_context_v1>() as u32;
            run.run_id = run_id;
            let status =
                unsafe { on_event(&bridge as *const Bridge as *mut c_void, &run, view(json)) };
            assert_eq!(status, raw::METASK_AGENTCORE_EVENT_CONTINUE);
            bridge.moved_run.load(Ordering::SeqCst)
        };
        let notice =
            r#"{"notification":{"message":"this session now sends it to Chat Completions."}}"#;
        assert_eq!(deliver(3, notice), 0, "no Run is going");
        bridge.root_run.store(3, Ordering::SeqCst);
        assert_eq!(deliver(7, notice), 0, "another Run's notification");
        assert_eq!(deliver(0, notice), 0, "a notification outside a Run");
        assert_eq!(deliver(3, r#"{"text_chunk":"x"}"#), 0, "not a notification");
        assert_eq!(deliver(3, notice), 3);
        bridge.moved_run.store(0, Ordering::SeqCst);
        bridge.end_root_run(3);
        assert_eq!(deliver(3, notice), 0, "after the Run ended");
    }

    #[test]
    fn on_pending_input_reflects_queued_input_flag() {
        let bridge = Bridge {
            sink: Arc::new(|_| {}),
            pending: Mutex::new(None),
            session_id: Mutex::new(None),
            aborting: AtomicBool::new(false),
            abandoned: Mutex::new(AbandonedNotice::default()),
            root_run: AtomicU64::new(0),
            moved_run: AtomicU64::new(0),
            unsaved_save: AtomicBool::new(false),
            queued_input: AtomicBool::new(false),
        };
        let mut run: raw::metask_agentcore_run_context_v1 = unsafe { std::mem::zeroed() };
        run.struct_size = size_of::<raw::metask_agentcore_run_context_v1>() as u32;
        assert_eq!(
            unsafe { on_pending_input(&bridge as *const Bridge as *mut c_void, &run) },
            0
        );
        bridge.queued_input.store(true, Ordering::Release);
        assert_eq!(
            unsafe { on_pending_input(&bridge as *const Bridge as *mut c_void, &run) },
            1
        );
        bridge.queued_input.store(false, Ordering::Release);
        assert_eq!(
            unsafe { on_pending_input(&bridge as *const Bridge as *mut c_void, &run) },
            0
        );
    }

    #[test]
    fn metask_refresh_request_omits_metask_object_before_abi_32() {
        let session = build_metask_refresh_request(Some(MetaskOffersAuth::Session), false);
        assert_eq!(session.expose(), OFFERS_REFRESH);

        let key = build_metask_refresh_request(
            Some(MetaskOffersAuth::Key {
                api_key: crate::route::Secret::new("sk-loopback-test-only"),
                base_url: Some("http://127.0.0.1:9".into()),
            }),
            false,
        );
        assert_eq!(key.expose(), OFFERS_REFRESH);
        assert!(!key.expose().contains("sk-loopback-test-only"));
        assert!(!key.expose().contains("metask"));
    }

    #[test]
    fn metask_refresh_request_includes_metask_route_from_abi_32() {
        let session = build_metask_refresh_request(Some(MetaskOffersAuth::Session), true);
        let session_json: serde_json::Value =
            serde_json::from_str(session.expose()).expect("valid json");
        assert_eq!(
            session_json,
            serde_json::json!({"refresh": true, "metask": {"via": "session"}})
        );

        let key = build_metask_refresh_request(
            Some(MetaskOffersAuth::Key {
                api_key: crate::route::Secret::new("sk-loopback-test-only"),
                base_url: Some("http://127.0.0.1:9".into()),
            }),
            true,
        );
        let key_json: serde_json::Value = serde_json::from_str(key.expose()).expect("valid json");
        assert_eq!(
            key_json,
            serde_json::json!({
                "refresh": true,
                "metask": {
                    "via": "key",
                    "api_key": "sk-loopback-test-only",
                    "base_url": "http://127.0.0.1:9",
                }
            })
        );

        let none = build_metask_refresh_request(None, true);
        assert_eq!(none.expose(), OFFERS_REFRESH);
    }
}
