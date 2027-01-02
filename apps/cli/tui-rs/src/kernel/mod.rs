pub mod event;
pub mod fake;
pub mod fake_share;
pub mod lean_wait;
pub mod protections;
#[cfg(feature = "kernel")]
pub mod real;
pub mod saved_place;
pub mod share;
pub mod share_steps;

use std::sync::Arc;

pub use event::CoreEvent;
pub use event::UiRequest;
pub use event::UiResponse;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PermissionRules {
    pub allow: Vec<String>,
    pub ask: Vec<String>,
    pub deny: Vec<String>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct RequestOverrides {
    pub temperature: Option<f32>,
    pub top_p: Option<f32>,
    pub max_tokens: Option<u32>,
}

impl RequestOverrides {
    pub fn is_empty(&self) -> bool {
        self.temperature.is_none() && self.top_p.is_none() && self.max_tokens.is_none()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RunOutcome {
    Completed,
    Aborted,
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StopReason {
    EndTurn,
    MaxTurns,
    Aborted,
    ToolError,
    ApiError,
    ToolLoop,
    CheckpointBudgetExhausted,
    CheckpointResourceLimit,
    Budget,
    Backgrounded,
}

impl StopReason {
    pub fn name(self) -> &'static str {
        match self {
            StopReason::EndTurn => "EndTurn",
            StopReason::MaxTurns => "MaxTurns",
            StopReason::Aborted => "Aborted",
            StopReason::ToolError => "ToolError",
            StopReason::ApiError => "ApiError",
            StopReason::ToolLoop => "ToolLoop",
            StopReason::CheckpointBudgetExhausted => "CheckpointBudgetExhausted",
            StopReason::CheckpointResourceLimit => "CheckpointResourceLimit",
            StopReason::Budget => "Budget",
            StopReason::Backgrounded => "Backgrounded",
        }
    }

    pub fn outcome(self) -> RunOutcome {
        match self {
            StopReason::EndTurn | StopReason::Backgrounded | StopReason::MaxTurns => {
                RunOutcome::Completed
            }
            StopReason::Aborted => RunOutcome::Aborted,
            _ => RunOutcome::Failed,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunEnd {
    pub outcome: RunOutcome,
    pub error: Option<String>,
    pub stop: Option<StopReason>,
    pub turns: u32,
    pub tool_calls: u32,
}

impl RunEnd {
    pub fn new(outcome: RunOutcome, error: Option<String>) -> Self {
        Self {
            outcome,
            error,
            stop: None,
            turns: 0,
            tool_calls: 0,
        }
    }

    pub fn stopped(stop: StopReason, turns: u32, tool_calls: u32) -> Self {
        Self {
            outcome: stop.outcome(),
            error: None,
            stop: Some(stop),
            turns,
            tool_calls,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ScriptAction {
    Submit(String),
    Notice(String),
    Stderr(String),
    Panic,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OffersAsk(pub u64);

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KernelMsg {
    Event(CoreEvent),
    UiRequest(UiRequest),
    RunEnded(RunEnd),
    Script(ScriptAction),
    TeamworkInterviewed(Result<String, String>),
    Compacted(Result<CompactReport, String>),
    ShellDone(Result<String, String>),
    OffersRefreshed {
        ask: OffersAsk,
        listed: Result<String, String>,
    },
    AllSessionsListed {
        seq: u64,
        listed: Result<String, String>,
    },
    OpenRouterListed(Result<usize, crate::route::openrouter_listing::Failure>),
    Warning(String),
    McpWait(bool),
    LeanWait(bool),
    Share(share::JobDone),
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct SessionInfo {
    pub version: String,
    pub model: String,
    pub model_line: String,
    pub cwd: String,
    pub permission_mode: String,
    pub bypass_disabled: bool,
    pub auto_disabled: bool,
    pub unbound: Option<String>,
    pub started_without_metask_sign_in: bool,
    pub first_start: bool,
    pub model_choice_pending: bool,
    pub notices: Vec<String>,
    pub banner_alerts: Vec<String>,
    pub config_problems: Option<String>,
    pub preset: Option<String>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ConfigProblems {
    pub hooks: usize,
    pub skills: usize,
    pub agents: usize,
}

pub const CONFIG_PROBLEMS_PREFIX: &str = "config issues: ";

impl ConfigProblems {
    pub fn summary(&self) -> Option<String> {
        let parts = [
            (self.hooks, "hook", "/hooks"),
            (self.skills, "skill", "/skills"),
            (self.agents, "agent", "/agents"),
        ];
        if parts.iter().all(|(count, _, _)| *count == 0) {
            return None;
        }
        let counts: Vec<String> = parts
            .iter()
            .filter(|(count, _, _)| *count != 0)
            .map(|(count, noun, _)| format!("{count} {noun}{}", if *count == 1 { "" } else { "s" }))
            .collect();
        let commands: Vec<&str> = parts
            .iter()
            .filter(|(count, _, _)| *count != 0)
            .map(|(_, _, command)| *command)
            .collect();
        Some(format!(
            "{} · see {}",
            counts.join(", "),
            commands.join(" ")
        ))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MetaskSignOut {
    Kept,
    Switched(String),
    Unbound(String),
}

pub const SIGNED_OUT_UNBOUND: &str = "No model is set up now: /login, or configure .env";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GoalCall {
    Get,
    Set(String),
    Edit(String),
    Budget(Option<u64>),
    Action(GoalAction),
    Clear,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GoalAction {
    Pause,
    Activate,
    Complete,
    Block,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionListQuery {
    pub query: String,
    pub source: String,
    pub sort: String,
    pub include_archived: bool,
}

impl Default for SessionListQuery {
    fn default() -> Self {
        Self {
            query: String::new(),
            source: "all".into(),
            sort: "updated_desc".into(),
            include_archived: false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Call {
    Conversation,
    Compact,
    Retry,
    Rewind(u64),
    ListSessions,
    ListSessionsQuery(SessionListQuery),
    ResolveSession {
        query: String,
        latest: bool,
        include_archived: bool,
    },
    RenameSession {
        session_id: String,
        custom_title: String,
    },
    Resume(String),
    Goal(GoalCall),
    GoalContinue,
    RunSkill(SkillRun),
    TeamworkInterview(String),
    Json(Slot, String),
}

fn changes_skill_overrides(request: &str) -> bool {
    match serde_json::from_str::<serde_json::Value>(request) {
        Ok(v) => v["changes"].as_array().is_some_and(|c| !c.is_empty()),
        Err(_) => true,
    }
}

impl Call {
    pub fn overlaps_run(&self) -> bool {
        match self {
            Call::Conversation
            | Call::ListSessions
            | Call::ListSessionsQuery(_)
            | Call::ResolveSession { .. }
            | Call::RenameSession { .. } => true,
            Call::Json(Slot::SkillOverrides, request) => !changes_skill_overrides(request),
            Call::Json(slot, _) => slot.overlaps_run(),
            _ => false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SkillRun {
    pub skill_id: String,
    pub catalog_revision: String,
    pub values: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Slot {
    Describe,
    SetReasoningEffort,
    SetAdditionalDirectories,
    ReloadHooks,
    Agents,
    McpDescribe,
    McpConfiguration,
    McpConnect,
    AuthStatus,
    AuthLogout,
    Providers,
    KgStatus,
    KgPlan,
    KgSync,
    SkillCatalog,
    SkillOverrides,
    SkillBind,
    TeamworkSnapshot,
    TeamworkPrepare,
    TeamworkInterview,
    TeamworkStart,
    ProviderDescribe,
    Offers,
    ResolveSelection,
    ProviderSetDefault,
    LoginBegin,
    LoginPoll,
    LoginSubmit,
    LoginComplete,
    LoginCancel,
}

impl Slot {
    fn overlaps_run(self) -> bool {
        matches!(
            self,
            Slot::Agents
                | Slot::ReloadHooks
                | Slot::McpDescribe
                | Slot::McpConfiguration
                | Slot::McpConnect
                | Slot::KgStatus
                | Slot::KgPlan
                | Slot::SkillCatalog
                | Slot::SkillOverrides
                | Slot::TeamworkSnapshot
                | Slot::Offers
                | Slot::ResolveSelection
        )
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CompactReport {
    pub outcome: CompactOutcome,
    pub before_tokens: u64,
    pub after_tokens: u64,
    pub messages: u64,
    pub window_tokens: u64,
    pub threshold: u64,
    pub reason: String,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum CompactOutcome {
    Compacted,
    #[default]
    NoChange,
    Degraded,
    Aborted,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OpenTarget {
    pub id: String,
    pub line: String,
    pub title: Option<String>,
    pub untitled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SwitchOutcome {
    pub messages: Vec<event::SavedMessage>,
    pub deferred_target: Option<OpenTarget>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reply {
    Done,
    Json(String),
    GoalUnsaved { json: String, why: String },
    Messages(Vec<event::SavedMessage>),
    Compact(CompactReport),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScheduledWakeup {
    pub id: String,
    pub next_fire_unix: i64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Wakeup {
    Unlisted,
    Absent,
    Pending(ScheduledWakeup),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WakeupStop {
    Unlisted,
    Absent,
    Cancelled,
}

#[derive(serde::Deserialize)]
struct JobListing {
    scheduled: Option<Vec<ScheduledJob>>,
}

#[derive(serde::Deserialize)]
struct ScheduledJob {
    id: String,
    next_fire_unix: i64,
    dynamic_wakeup: Option<bool>,
}

pub fn wakeup_in(listing: &str) -> Result<Wakeup, String> {
    let listing: JobListing =
        serde_json::from_str(listing).map_err(|_| "InvalidResponse".to_string())?;
    let Some(jobs) = listing.scheduled else {
        return Ok(Wakeup::Unlisted);
    };
    let mut pending = None;
    for job in jobs {
        let dynamic = job
            .dynamic_wakeup
            .ok_or_else(|| "WakeupIdentityUnavailable".to_string())?;
        if !dynamic {
            continue;
        }
        if pending.is_some() {
            return Err("InvalidResponse".to_string());
        }
        pending = Some(ScheduledWakeup {
            id: job.id,
            next_fire_unix: job.next_fire_unix,
        });
    }
    Ok(pending.map_or(Wakeup::Absent, Wakeup::Pending))
}

pub fn stop_wakeup<K: Kernel + ?Sized>(kernel: &mut K) -> Result<WakeupStop, String> {
    match kernel.pending_wakeup()? {
        Wakeup::Unlisted => Ok(WakeupStop::Unlisted),
        Wakeup::Absent => Ok(WakeupStop::Absent),
        Wakeup::Pending(wakeup) => kernel
            .cancel_wakeup(&wakeup)
            .map(|()| WakeupStop::Cancelled),
    }
}

pub type KernelSink = Arc<dyn Fn(KernelMsg) + Send + Sync>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct MetaskCredential {
    pub sign_in: bool,
    pub key: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Readiness {
    pub providers: Vec<String>,
    pub local_config: Option<String>,
    pub metask: MetaskCredential,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum ReadinessCheck {
    #[default]
    Unsupported,
    Judged(Readiness),
    Failed(String),
}

impl ReadinessCheck {
    pub fn judged(self) -> Option<Readiness> {
        match self {
            Self::Judged(readiness) => Some(readiness),
            _ => None,
        }
    }
}

pub trait Kernel {
    fn session_info(&self) -> SessionInfo;
    fn run_input(&mut self, text: &str) -> Result<(), String>;
    fn run_macro(&mut self, text: &str) -> Result<(), String>;
    fn submit_input(&mut self, text: &str) -> Result<u64, String>;
    fn abort(&mut self);
    fn answer(&mut self, response: UiResponse);
    fn new_session(&mut self) -> Result<(), String>;
    fn debug_advance(&mut self) -> bool {
        false
    }
    fn debug_steps(&self) -> usize {
        0
    }
    fn resume_id(&self) -> Option<String> {
        None
    }
    fn open_session_id(&self) -> Option<String> {
        None
    }
    fn resume_hint_target(&mut self) -> Option<String> {
        None
    }
    fn wants_resume_picker(&self) -> bool {
        false
    }
    fn take_rebound_skills(&mut self) -> Option<Result<String, String>> {
        None
    }
    fn failed_start(&self) -> Option<crate::app::load_failure::FailedStart> {
        None
    }
    fn poll_events(&mut self) -> Result<(), String> {
        Ok(())
    }
    fn list_tasks(&mut self) -> Option<String> {
        None
    }
    fn saved_messages(&mut self) -> Vec<event::SavedMessage> {
        Vec::new()
    }
    fn run_shell(&mut self, _command: &str) -> Result<String, String> {
        Err("Unsupported".to_string())
    }
    fn start_shell(&mut self, _command: &str) -> Result<(), String> {
        Err("Unsupported".to_string())
    }
    fn agent_output(&mut self, _id: &str) -> Result<String, String> {
        Err("Unsupported".to_string())
    }
    fn cancel_agent(&mut self, _id: &str) -> Result<(), String> {
        Err("Unsupported".to_string())
    }
    fn take_due(&mut self) -> Result<Vec<String>, String> {
        Ok(Vec::new())
    }
    fn pending_wakeup(&mut self) -> Result<Wakeup, String> {
        Ok(Wakeup::Absent)
    }
    fn cancel_wakeup(&mut self, _wakeup: &ScheduledWakeup) -> Result<(), String> {
        Err("Unsupported".to_string())
    }
    fn refresh_offers(&mut self) -> Result<OffersAsk, String> {
        Err("Unsupported".to_string())
    }
    fn refresh_openrouter(
        &mut self,
        _when: crate::route::openrouter_listing::When,
    ) -> Result<bool, String> {
        Ok(false)
    }
    fn mark_unbound(&mut self, _why: &str) {}
    fn run_finished(&mut self) -> bool {
        false
    }
    fn take_notices(&mut self) -> Vec<String> {
        Vec::new()
    }
    fn interview_finished(&mut self) {}
    fn compact_finished(&mut self) {}
    fn shell_finished(&mut self) {}
    fn set_pending_input(&mut self, _pending: bool) {}
    fn failure_route(&self) -> Option<crate::app::next_step::Route> {
        None
    }
    fn kill_background_jobs(&mut self) -> Result<usize, String> {
        Err("Unsupported".to_string())
    }
    fn update_permission_rules(&mut self, _rules: &PermissionRules) -> Result<(), String> {
        Ok(())
    }
    fn set_permission_mode(&mut self, _mode: &str) -> Result<(), String> {
        Err("Unsupported".to_string())
    }
    fn model_offers(&mut self) -> Result<String, String> {
        Err("Unsupported".to_string())
    }
    fn readiness(&mut self) -> ReadinessCheck {
        ReadinessCheck::Unsupported
    }
    fn current_offer(&self) -> Option<String> {
        None
    }
    fn select_offer(&mut self, _commit: &crate::app::model_picker::Commit) -> Result<(), String> {
        Err("Unsupported".to_string())
    }
    fn route_summary(&self) -> Option<crate::route::RouteSummary> {
        None
    }
    fn metask_refresh_endpoint(&self) -> Option<String> {
        None
    }
    fn start_model_source(&self) -> Option<crate::route::start::StartModelSource> {
        None
    }
    fn has_endpoint_override(&self) -> bool {
        false
    }
    fn rebind(
        &mut self,
        _provider: &str,
        _model: Option<&str>,
        _effort: Option<&str>,
    ) -> Result<(), String> {
        Err("Unsupported".to_string())
    }
    fn adopt_login(&mut self, _provider: &str) -> Result<bool, String> {
        Ok(false)
    }
    fn adopt_metask_sign_out(&mut self) -> MetaskSignOut {
        MetaskSignOut::Kept
    }
    fn call(&mut self, _call: &Call) -> Result<Reply, String> {
        Err("Unsupported".to_string())
    }
    fn start_all_sessions_list(&mut self, _seq: u64, _query: &SessionListQuery) {}
    fn switch_folder(
        &mut self,
        _folder: &std::path::Path,
        _target: &OpenTarget,
    ) -> Result<SwitchOutcome, String> {
        Err("Unsupported".to_string())
    }
    fn rename_session_in(
        &mut self,
        cwd: Option<&str>,
        session_id: &str,
        custom_title: &str,
    ) -> Result<String, String> {
        let _ = cwd;
        self.call(&Call::RenameSession {
            session_id: session_id.to_string(),
            custom_title: custom_title.to_string(),
        })
        .map(|reply| match reply {
            Reply::Json(json) => json,
            _ => String::new(),
        })
    }
    fn sharing(&self) -> bool {
        false
    }
    fn begin_sharing(&mut self) -> bool {
        self.sharing()
    }
    fn startup_target(&self) -> Option<OpenTarget> {
        None
    }
    fn open_startup_target(&mut self) -> Result<(), String> {
        Ok(())
    }
    fn probe_sessions(&mut self, _ids: &[String]) -> Result<Vec<share::Probe>, String> {
        Err(share::UNSUPPORTED.to_string())
    }
    fn request_handoff(&mut self, _session_id: &str) -> share::HandoffAnswer {
        share::HandoffAnswer::Failed(share::UNSUPPORTED.to_string())
    }
    fn cancel_handoff(
        &mut self,
        _session_id: &str,
        _request: &share::RequestId,
    ) -> Result<(), String> {
        Err(share::UNSUPPORTED.to_string())
    }
    fn poll_handoff(&mut self, _host_wakeups: u32) -> Result<Option<share::SeenRequest>, String> {
        Err(share::UNSUPPORTED.to_string())
    }
    fn decline_handoff(
        &mut self,
        _request: &share::RequestId,
        _reason: share::HostReason,
    ) -> Result<(), String> {
        Err(share::UNSUPPORTED.to_string())
    }
    fn abort_yield(&mut self) -> Result<(), String> {
        Err(share::UNSUPPORTED.to_string())
    }
    fn start_job(&mut self, _id: share::JobId, _job: &share::Job) -> Result<(), String> {
        Err(share::UNSUPPORTED.to_string())
    }
    fn fork_progress(&mut self, _job: share::JobId) -> Option<share::ForkProgress> {
        None
    }
    fn adopt_opened(&mut self, _job: share::JobId) -> Result<(), String> {
        Err(share::UNSUPPORTED.to_string())
    }
    fn discard_opened(&mut self, _job: share::JobId) {}
    fn release_session(&mut self, _view: &str) -> Result<(), String> {
        Err(share::UNSUPPORTED.to_string())
    }
    fn settle_for_exit(
        &mut self,
        _clock: &share_steps::ExitClock,
        _stop: &mut dyn FnMut(std::time::Duration) -> bool,
    ) -> share::Exit {
        share::Exit::Unfinished
    }
    fn save_unsaved(&self) -> bool {
        false
    }
    fn wind_down(
        &mut self,
        _clock: &share_steps::ExitClock,
        _stop: &mut dyn FnMut(std::time::Duration) -> bool,
    ) -> bool {
        true
    }
    fn goal_anchor(&mut self) -> Option<share::ContentId> {
        None
    }
    fn store_goal_anchor(&mut self, _content_id: Option<&share::ContentId>) {}
    fn state_root(&self) -> Option<std::path::PathBuf> {
        None
    }
    fn sessions_root(&self) -> Option<std::path::PathBuf> {
        None
    }
    fn export_session(&mut self, _dest_dir: &std::path::Path) -> Result<Option<String>, String> {
        Err("Unsupported".to_string())
    }
    fn feedback(&mut self, args: &[String], wait: bool) -> Result<String, String> {
        let root = self.state_root();
        if wait {
            cli_stdout(self, args, root.as_deref(), FEEDBACK_TIMEOUT)
        } else {
            spawn_cli(self, args, root.as_deref()).map(|()| String::new())
        }
    }
    fn spawn(
        &mut self,
        command: &mut std::process::Command,
    ) -> std::io::Result<std::process::Child> {
        command.spawn()
    }
}

pub const CLI_BIN_ENV: &str = "METACODES_TUI_CLI";

pub const INVOKED_COMMAND_ENV: &str = "METACODES_INVOKED_COMMAND";

pub fn is_command_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && !name.starts_with(['-', '.'])
        && name
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b'+' | b'-'))
}

pub const CLI_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(20);

pub const CLI_PROGRAM: &str = if cfg!(windows) {
    "metacodes.exe"
} else {
    "metacodes"
};

pub const DEFAULT_STATE_DIR: &str = ".metacodes";

pub fn without_verbatim(path: std::path::PathBuf) -> std::path::PathBuf {
    let Some(text) = path.to_str() else {
        return path;
    };
    if let Some(rest) = text.strip_prefix(r"\\?\") {
        if starts_with_ignore_ascii_case(rest, r"UNC\") {
            return std::path::PathBuf::from(format!(r"\\{}", &rest[4..]));
        }
        if rest.as_bytes().get(1) == Some(&b':') {
            return std::path::PathBuf::from(rest);
        }
    }
    path
}

fn starts_with_ignore_ascii_case(text: &str, prefix: &str) -> bool {
    text.as_bytes()
        .get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix.as_bytes()))
}

pub fn real_path(path: &std::path::Path) -> std::io::Result<std::path::PathBuf> {
    path.canonicalize().map(without_verbatim)
}

pub fn install_dir_of(exe: &std::path::Path) -> Option<std::path::PathBuf> {
    let dir = real_path(exe).ok()?.parent()?.to_path_buf();
    dir.join(CLI_PROGRAM).is_file().then_some(dir)
}

pub const STATE_ENV: &str = "METACODES_HOME";

pub const SESSIONS_ENV: &str = "METACODES_SESSIONS_DIR";

pub const METASK_HOME_ENV: &str = "METASK_HOME";

pub const SHARED_HOME_DIR: &str = ".metask";

pub const SHARED_SESSIONS_SUBDIR: &str = "sessions";

pub const INSTALL_MANIFEST: &str = "etc/metacodes/install.json";

pub const INSTALL_SCHEMA: &str = "metacodes-install-v1";

const MAX_MANIFEST_BYTES: usize = 16 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StateRootError {
    NotAbsolute,
    ManifestUnreadable,
    ManifestInvalid,
    NoStateRoot,
}

impl StateRootError {
    pub fn message(self) -> String {
        self.message_in(cfg!(windows))
    }

    pub fn message_in(self, windows: bool) -> String {
        match self {
            StateRootError::NotAbsolute => {
                format!(
                    "error: the state root must be an absolute path (--state-dir / {STATE_ENV})"
                )
            }
            StateRootError::ManifestUnreadable => format!(
                "error: this install's {INSTALL_MANIFEST} is unreadable; fix it, or override with --state-dir / {STATE_ENV}"
            ),
            StateRootError::ManifestInvalid => format!(
                "error: this install's {INSTALL_MANIFEST} is invalid; fix it, or override with --state-dir / {STATE_ENV}"
            ),
            StateRootError::NoStateRoot if windows => format!(
                "metacodes-tui: --state-dir, {STATE_ENV}, HOME or USERPROFILE is required; a HOME that is not a Windows absolute path (drive, UNC or MSYS form) is not used"
            ),
            StateRootError::NoStateRoot => {
                format!("metacodes-tui: --state-dir, {STATE_ENV} or HOME is required")
            }
        }
    }
}

pub fn resolve_state_root(
    flag: Option<&std::path::Path>,
    env: Option<std::ffi::OsString>,
    exe: Option<&std::path::Path>,
    home: HomeInputs,
) -> Result<std::path::PathBuf, StateRootError> {
    let given = |v: Option<std::ffi::OsString>| v.filter(|d| !d.is_empty());
    let root = if let Some(dir) = flag.filter(|d| !d.as_os_str().is_empty()) {
        if !dir.is_absolute() {
            return Err(StateRootError::NotAbsolute);
        }
        dir.to_path_buf()
    } else if let Some(dir) = given(env) {
        let dir = std::path::PathBuf::from(dir);
        if !dir.is_absolute() {
            return Err(StateRootError::NotAbsolute);
        }
        dir
    } else if let Some(root) = exe
        .and_then(|e| e.parent())
        .and_then(|bin| bin.parent())
        .map(manifest_root)
        .transpose()?
        .flatten()
    {
        root
    } else {
        let home = home_from_in(home, cfg!(windows)).ok_or(StateRootError::NoStateRoot)?;
        home.join(DEFAULT_STATE_DIR)
    };
    Ok(trim_trailing_separators(without_verbatim(root)))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionsRootError {
    NotAbsolute,
    VerbatimUnsupported,
}

impl SessionsRootError {
    pub fn message(self) -> String {
        match self {
            SessionsRootError::NotAbsolute => format!(
                "error: the sessions root must be an absolute path (--sessions-dir / {SESSIONS_ENV} / {METASK_HOME_ENV})"
            ),
            SessionsRootError::VerbatimUnsupported => format!(
                "error: the sessions root (--sessions-dir / {SESSIONS_ENV} / {METASK_HOME_ENV}) is a Windows verbatim path (\\\\?\\) with no plain drive-letter or UNC spelling of the same file within MAX_PATH"
            ),
        }
    }
}

const WIN32_MAX_PLAIN_PATH_UNITS: usize = 259;

fn is_win32_reserved_name(component: &str) -> bool {
    let stem_end = component.find(['.', ':']).unwrap_or(component.len());
    let stem = component[..stem_end].trim_end_matches(' ');
    if ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"]
        .iter()
        .any(|name| stem.eq_ignore_ascii_case(name))
    {
        return true;
    }
    for prefix in ["COM", "LPT"] {
        if stem.len() > prefix.len() && starts_with_ignore_ascii_case(stem, prefix) {
            let suffix = &stem[prefix.len()..];
            if [
                "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "\u{00B9}", "\u{00B2}",
                "\u{00B3}",
            ]
            .contains(&suffix)
            {
                return true;
            }
        }
    }
    false
}

fn is_plain_win32_component(component: &str) -> bool {
    if component.is_empty() || component.ends_with('.') || component.ends_with(' ') {
        return false;
    }
    if component.contains('/') {
        return false;
    }
    !is_win32_reserved_name(component)
}

fn plain_win32_components(tail: &str, min_count: usize) -> bool {
    if tail.is_empty() {
        return min_count == 0;
    }
    let mut count = 0usize;
    let mut iter = tail.split('\\').peekable();
    while let Some(component) = iter.next() {
        if component.is_empty() && iter.peek().is_none() && count > 0 {
            break;
        }
        if !is_plain_win32_component(component) {
            return false;
        }
        count += 1;
    }
    count >= min_count
}

fn is_unsupported_verbatim(path: &std::path::Path) -> bool {
    let Some(text) = path.to_str() else {
        return false;
    };
    let Some(rest) = text.strip_prefix(r"\\?\") else {
        return false;
    };
    let bytes = rest.as_bytes();
    if bytes.len() >= 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && bytes[2] == b'\\' {
        return !plain_win32_components(&rest[3..], 0)
            || rest.encode_utf16().count() > WIN32_MAX_PLAIN_PATH_UNITS;
    }
    if starts_with_ignore_ascii_case(rest, r"UNC\") {
        let tail = &rest[4..];
        if tail == "?" || tail.starts_with(r"?\") {
            return true;
        }
        let plain_len = 2 + tail.encode_utf16().count();
        return !plain_win32_components(tail, 2) || plain_len > WIN32_MAX_PLAIN_PATH_UNITS;
    }
    true
}

fn validate_sessions_path(
    raw: std::path::PathBuf,
) -> Result<std::path::PathBuf, SessionsRootError> {
    if is_unsupported_verbatim(&raw) {
        return Err(SessionsRootError::VerbatimUnsupported);
    }
    let plain = without_verbatim(raw);
    if !plain.is_absolute() {
        return Err(SessionsRootError::NotAbsolute);
    }
    Ok(trim_trailing_separators(plain))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionsRootSource {
    Flag,
    Env,
    MetaskHome,
    StateRoot,
    DefaultShared,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedSessionsRoot {
    pub path: std::path::PathBuf,
    pub source: SessionsRootSource,
}

pub fn resolve_sessions_root(
    flag: Option<&std::path::Path>,
    env: Option<std::ffi::OsString>,
    metask_home: Option<std::ffi::OsString>,
) -> Result<Option<std::path::PathBuf>, SessionsRootError> {
    let given = |v: Option<std::ffi::OsString>| v.filter(|d| !d.is_empty());
    if let Some(dir) = flag.filter(|d| !d.as_os_str().is_empty()) {
        return validate_sessions_path(dir.to_path_buf()).map(Some);
    }
    if let Some(dir) = given(env) {
        return validate_sessions_path(std::path::PathBuf::from(dir)).map(Some);
    }
    if let Some(dir) = given(metask_home) {
        return validate_sessions_path(std::path::PathBuf::from(dir))
            .map(|p| Some(p.join(SHARED_SESSIONS_SUBDIR)));
    }
    Ok(None)
}

pub fn resolve_sessions_root_with_defaults(
    flag: Option<&std::path::Path>,
    env: Option<std::ffi::OsString>,
    metask_home: Option<std::ffi::OsString>,
    state_flag: Option<&std::path::Path>,
    state_env: Option<std::ffi::OsString>,
    state_root: &std::path::Path,
    home: HomeInputs,
) -> Result<ResolvedSessionsRoot, SessionsRootError> {
    resolve_sessions_root_with_defaults_in(
        flag,
        env,
        metask_home,
        state_flag,
        state_env,
        state_root,
        home,
        cfg!(windows),
    )
}

#[allow(clippy::too_many_arguments)]
pub fn resolve_sessions_root_with_defaults_in(
    flag: Option<&std::path::Path>,
    env: Option<std::ffi::OsString>,
    metask_home: Option<std::ffi::OsString>,
    state_flag: Option<&std::path::Path>,
    state_env: Option<std::ffi::OsString>,
    state_root: &std::path::Path,
    home: HomeInputs,
    windows: bool,
) -> Result<ResolvedSessionsRoot, SessionsRootError> {
    let given = |v: Option<std::ffi::OsString>| v.filter(|d| !d.is_empty());
    if let Some(dir) = flag.filter(|d| !d.as_os_str().is_empty()) {
        return validate_sessions_path(dir.to_path_buf()).map(|path| ResolvedSessionsRoot {
            path,
            source: SessionsRootSource::Flag,
        });
    }
    if let Some(dir) = given(env) {
        return validate_sessions_path(std::path::PathBuf::from(dir)).map(|path| {
            ResolvedSessionsRoot {
                path,
                source: SessionsRootSource::Env,
            }
        });
    }
    if let Some(dir) = given(metask_home) {
        return validate_sessions_path(std::path::PathBuf::from(dir)).map(|p| {
            ResolvedSessionsRoot {
                path: p.join(SHARED_SESSIONS_SUBDIR),
                source: SessionsRootSource::MetaskHome,
            }
        });
    }
    let explicit_state =
        state_flag.is_some_and(|d| !d.as_os_str().is_empty()) || given(state_env).is_some();
    if explicit_state {
        return Ok(ResolvedSessionsRoot {
            path: trim_trailing_separators(without_verbatim(state_root.to_path_buf())),
            source: SessionsRootSource::StateRoot,
        });
    }
    if let Some(raw_home) = raw_home_from_in(home, windows) {
        if is_unsupported_verbatim(&raw_home) {
            return Err(SessionsRootError::VerbatimUnsupported);
        }
        return Ok(ResolvedSessionsRoot {
            path: trim_trailing_separators(
                without_verbatim(raw_home)
                    .join(SHARED_HOME_DIR)
                    .join(SHARED_SESSIONS_SUBDIR),
            ),
            source: SessionsRootSource::DefaultShared,
        });
    }
    Ok(ResolvedSessionsRoot {
        path: trim_trailing_separators(without_verbatim(state_root.to_path_buf())),
        source: SessionsRootSource::StateRoot,
    })
}

pub fn prepare_tui_sessions_dir(
    resolved: ResolvedSessionsRoot,
    state_dir: &std::path::Path,
) -> (Option<std::path::PathBuf>, Option<String>) {
    match resolved.source {
        SessionsRootSource::StateRoot => (None, None),
        SessionsRootSource::DefaultShared => {
            if let Err(err) = std::fs::create_dir_all(&resolved.path) {
                (
                    Some(state_dir.to_path_buf()),
                    Some(format!(
                        "warning: cannot create shared sessions root {} ({err}); falling back to {}\n",
                        resolved.path.display(),
                        state_dir.display()
                    )),
                )
            } else {
                (Some(resolved.path), None)
            }
        }
        _ => (Some(resolved.path), None),
    }
}

fn raw_home_from_in(inputs: HomeInputs, windows: bool) -> Option<std::path::PathBuf> {
    if !windows {
        return inputs
            .home
            .filter(|v| !v.is_empty())
            .or_else(|| inputs.profile.filter(|v| !v.is_empty()))
            .map(std::path::PathBuf::from);
    }
    if let Some(raw) = inputs.home.filter(|v| !v.is_empty()) {
        let path = std::path::PathBuf::from(&raw);
        if is_unsupported_verbatim(&path) {
            return Some(path);
        }
        if let Some(text) = without_verbatim(path).to_str().and_then(windows_home_text) {
            return Some(std::path::PathBuf::from(text));
        }
    }
    if let Some(raw) = inputs.profile.filter(|v| !v.is_empty()) {
        let path = std::path::PathBuf::from(&raw);
        if is_unsupported_verbatim(&path) {
            return Some(path);
        }
        let plain = without_verbatim(path);
        if plain.to_str().is_some_and(is_windows_absolute) {
            return Some(plain);
        }
    }
    inputs
        .drive_path
        .and_then(|path| path.into_string().ok())
        .filter(|path| is_windows_absolute(path))
        .map(std::path::PathBuf::from)
}

fn manifest_root(prefix: &std::path::Path) -> Result<Option<std::path::PathBuf>, StateRootError> {
    use std::io::Read;
    let path = prefix.join(INSTALL_MANIFEST);
    let file = match std::fs::File::open(&path) {
        Ok(file) => file,
        Err(_) if !path.exists() => return Ok(None),
        Err(_) => return Err(StateRootError::ManifestUnreadable),
    };
    let mut bytes = Vec::new();
    file.take(MAX_MANIFEST_BYTES as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| StateRootError::ManifestUnreadable)?;
    if bytes.len() >= MAX_MANIFEST_BYTES {
        return Err(StateRootError::ManifestInvalid);
    }
    let manifest: serde_json::Value =
        serde_json::from_slice(&bytes).map_err(|_| StateRootError::ManifestInvalid)?;
    let field = |name: &str| manifest.get(name).and_then(serde_json::Value::as_str);
    if field("schema_version") != Some(INSTALL_SCHEMA) {
        return Err(StateRootError::ManifestInvalid);
    }
    let root = field("state_root")
        .filter(|r| !r.is_empty())
        .ok_or(StateRootError::ManifestInvalid)?;
    let root = std::path::Path::new(root);
    Ok(Some(if root.is_absolute() {
        root.to_path_buf()
    } else {
        prefix.join(root)
    }))
}

fn trim_trailing_separators(path: std::path::PathBuf) -> std::path::PathBuf {
    let text = path.to_string_lossy();
    let mut end = text.len();
    while end > 1 && matches!(text.as_bytes()[end - 1], b'/' | b'\\') {
        if end == 3 && text.as_bytes()[1] == b':' {
            break;
        }
        end -= 1;
    }
    if end == text.len() {
        return path;
    }
    std::path::PathBuf::from(&text[..end])
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HomeInputs {
    pub home: Option<std::ffi::OsString>,
    pub profile: Option<std::ffi::OsString>,
    pub drive_path: Option<std::ffi::OsString>,
}

impl HomeInputs {
    pub fn from_env() -> Self {
        let windows = cfg!(windows);
        HomeInputs {
            home: std::env::var_os("HOME"),
            profile: if windows {
                std::env::var_os("USERPROFILE")
            } else {
                None
            },
            drive_path: if windows {
                home_drive_path(std::env::var_os("HOMEDRIVE"), std::env::var_os("HOMEPATH"))
            } else {
                None
            },
        }
    }
}

pub fn home_drive_path(
    drive: Option<std::ffi::OsString>,
    path: Option<std::ffi::OsString>,
) -> Option<std::ffi::OsString> {
    let mut joined = drive.filter(|d| !d.is_empty())?;
    joined.push(path.filter(|p| !p.is_empty())?);
    Some(joined)
}

pub fn home_from(
    home: Option<std::ffi::OsString>,
    profile: Option<std::ffi::OsString>,
) -> Option<std::path::PathBuf> {
    home_from_in(
        HomeInputs {
            home,
            profile,
            drive_path: None,
        },
        cfg!(windows),
    )
}

pub fn home_from_in(inputs: HomeInputs, windows: bool) -> Option<std::path::PathBuf> {
    if !windows {
        return env_path(inputs.home).or_else(|| env_path(inputs.profile));
    }
    if let Some(native) = env_path(inputs.home.clone())
        .as_deref()
        .and_then(std::path::Path::to_str)
        .and_then(windows_home_text)
    {
        return Some(std::path::PathBuf::from(native));
    }
    if let Some(profile) =
        env_path(inputs.profile).filter(|profile| profile.to_str().is_some_and(is_windows_absolute))
    {
        return Some(profile);
    }
    inputs
        .drive_path
        .and_then(|path| path.into_string().ok())
        .filter(|path| is_windows_absolute(path))
        .map(std::path::PathBuf::from)
}

fn windows_home_text(home: &str) -> Option<String> {
    if is_windows_absolute(home) {
        return Some(home.to_string());
    }
    msys_drive_home(home)
}

fn is_windows_absolute(path: &str) -> bool {
    let bytes = path.as_bytes();
    if bytes.len() >= 3
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && (bytes[2] == b'\\' || bytes[2] == b'/')
    {
        return true;
    }
    let unc = path.strip_prefix(r"\\").or_else(|| path.strip_prefix("//"));
    unc.is_some_and(|rest| {
        let mut parts = rest.split(['\\', '/']).filter(|part| !part.is_empty());
        parts.next().is_some() && parts.next().is_some()
    })
}

fn msys_drive_home(path: &str) -> Option<String> {
    let rest = path
        .strip_prefix("/cygdrive/")
        .or_else(|| path.strip_prefix('/'))?;
    let mut chars = rest.chars();
    let letter = chars.next().filter(char::is_ascii_alphabetic)?;
    let tail = chars.as_str();
    let tail = match tail.strip_prefix('/') {
        Some(tail) => tail,
        None if tail.is_empty() => "",
        None => return None,
    };
    Some(format!(
        "{}:\\{}",
        letter.to_ascii_uppercase(),
        tail.replace('/', "\\")
    ))
}

pub fn env_path(value: Option<std::ffi::OsString>) -> Option<std::path::PathBuf> {
    value
        .filter(|v| !v.is_empty())
        .map(|v| without_verbatim(std::path::PathBuf::from(v)))
}

pub fn home_dir() -> Option<std::path::PathBuf> {
    home_from_in(HomeInputs::from_env(), cfg!(windows))
}

pub fn install_dir() -> Option<std::path::PathBuf> {
    install_dir_of(&std::env::current_exe().ok()?)
}

pub fn cli_program_in(
    named: Option<std::ffi::OsString>,
    install: Option<&std::path::Path>,
) -> std::ffi::OsString {
    if let Some(named) = named {
        return named;
    }
    match install {
        Some(dir) => dir.join(CLI_PROGRAM).into_os_string(),
        None => CLI_PROGRAM.into(),
    }
}

pub const FEEDBACK_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(90);

fn cli_command(
    args: &[String],
    state_root: Option<&std::path::Path>,
    sessions_root: Option<&std::path::Path>,
) -> (std::ffi::OsString, std::process::Command) {
    let program = cli_program_in(std::env::var_os(CLI_BIN_ENV), install_dir().as_deref());
    let mut command = std::process::Command::new(&program);
    command.args(args).stdin(std::process::Stdio::null());
    if let Some(root) = state_root {
        command.env(STATE_ENV, root);
    }
    if let Some(root) = sessions_root {
        command.env(SESSIONS_ENV, root);
    }
    (program, command)
}

fn cli_output<K: Kernel + ?Sized>(
    kernel: &mut K,
    args: &[String],
    state_root: Option<&std::path::Path>,
    timeout: std::time::Duration,
) -> Result<std::process::Output, String> {
    let sessions_root = kernel.sessions_root();
    let (program, mut command) = cli_command(args, state_root, sessions_root.as_deref());
    command
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped());
    let child = kernel
        .spawn(&mut command)
        .map_err(|e| format!("{}: {e}", program.to_string_lossy()))?;
    let pid = child.id();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(child.wait_with_output());
    });
    match rx.recv_timeout(timeout) {
        Ok(output) => output.map_err(|e| e.to_string()),
        Err(_) => {
            kill_pid(pid);
            Err(format!(
                "{} {} did not finish in {} s",
                program.to_string_lossy(),
                args.join(" "),
                timeout.as_secs()
            ))
        }
    }
}

pub fn run_cli<K: Kernel + ?Sized>(
    kernel: &mut K,
    args: &[String],
    state_root: Option<&std::path::Path>,
) -> Result<String, String> {
    let output = cli_output(kernel, args, state_root, CLI_TIMEOUT)?;
    let mut text = String::from_utf8_lossy(&output.stdout).into_owned();
    text.push_str(&String::from_utf8_lossy(&output.stderr));
    if output.status.success() {
        Ok(text)
    } else {
        Err(text)
    }
}

pub fn cli_stdout<K: Kernel + ?Sized>(
    kernel: &mut K,
    args: &[String],
    state_root: Option<&std::path::Path>,
    timeout: std::time::Duration,
) -> Result<String, String> {
    let output = cli_output(kernel, args, state_root, timeout)?;
    if output.status.success() {
        Ok(String::from_utf8_lossy(&output.stdout).into_owned())
    } else {
        Err(String::from_utf8_lossy(&output.stderr).trim().to_string())
    }
}

pub fn spawn_cli<K: Kernel + ?Sized>(
    kernel: &mut K,
    args: &[String],
    state_root: Option<&std::path::Path>,
) -> Result<(), String> {
    let sessions_root = kernel.sessions_root();
    let (program, mut command) = cli_command(args, state_root, sessions_root.as_deref());
    command
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    let mut child = kernel
        .spawn(&mut command)
        .map_err(|e| format!("{}: {e}", program.to_string_lossy()))?;
    std::thread::spawn(move || {
        let _ = child.wait();
    });
    Ok(())
}

#[cfg(unix)]
fn kill_pid(pid: u32) {
    if let Ok(pid) = libc::pid_t::try_from(pid) {
        unsafe {
            libc::kill(pid, libc::SIGKILL);
        }
    }
}

#[cfg(windows)]
fn kill_pid(pid: u32) {
    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::System::Threading::OpenProcess;
    use windows_sys::Win32::System::Threading::PROCESS_TERMINATE;
    use windows_sys::Win32::System::Threading::TerminateProcess;
    unsafe {
        let handle = OpenProcess(PROCESS_TERMINATE, 0, pid);
        if !handle.is_null() {
            TerminateProcess(handle, 1);
            CloseHandle(handle);
        }
    }
}
