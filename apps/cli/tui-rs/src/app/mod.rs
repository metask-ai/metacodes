pub mod agents;
pub mod answer_queue;
pub mod attach;
pub mod calls;
pub mod dialog;
pub mod feedback;
pub mod gate;
pub mod gateway_list;
pub mod goal;
pub mod help;
pub mod lines;
pub mod load_failure;
pub mod login;
pub mod login_flow;
pub mod mcp;
pub mod metask;
pub mod model_picker;
pub mod next_step;
pub mod openrouter;
pub mod oversize;
pub mod preview;
pub mod pricing;
pub mod proxy_notice;
pub mod reports;
pub mod retired_model;
pub mod run;
pub mod sessions;
pub mod settings;
pub mod share_text;
pub mod skills;
pub mod splash_play;
pub mod startup;
pub mod stopping;
pub mod teamwork;
pub mod terminal;
pub mod viewer;

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::collections::HashMap;
use std::collections::HashSet;
use std::time::Duration;
use std::time::Instant;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;

use crate::commands;
use crate::commands::DuringReply;
use crate::composer::Composer;
use crate::composer::ComposerAction;
use crate::composer::Flushed;
use crate::composer::complete;
use crate::composer::paste;
use crate::kernel::CoreEvent;
use crate::kernel::KernelMsg;
use crate::kernel::RunEnd;
use crate::kernel::RunOutcome;
use crate::kernel::ScriptAction;
use crate::kernel::SessionInfo;
use crate::kernel::StopReason;
use crate::kernel::UiResponse;
use crate::kernel::event::AgentLifecycle;
use crate::kernel::event::Disposition;
use crate::kernel::event::ModelError;
use crate::kernel::event::PermissionChoice;
use crate::kernel::event::SavedMessage;
use crate::kernel::event::TaskEntry;
use crate::kernel::event::TasksChanged;
use crate::kernel::event::ToolResult;
use crate::kernel::event::ToolStart;
use crate::kernel::event::Usage;
use crate::kernel::event::WaitNoticeKind;
use crate::kernel::event::parse_task_list;
use crate::transcript::Cell;
use crate::transcript::CellKind;
use crate::transcript::ToolOutcome;
use crate::transcript::Transcript;
use crate::transcript::tool_card;
use crate::view;
use dialog::Dialog;
use dialog::DialogOutcome;

pub const DOUBLE_PRESS: Duration = Duration::from_millis(800);
pub const HISTORY_MAX: usize = 1000;

pub const VERBS: [&str; 50] = [
    "Thinking",
    "Pondering",
    "Cooking",
    "Brewing",
    "Conjuring",
    "Noodling",
    "Computing",
    "Crunching",
    "Churning",
    "Tinkering",
    "Wrangling",
    "Sculpting",
    "Assembling",
    "Orchestrating",
    "Synthesizing",
    "Untangling",
    "Percolating",
    "Marinating",
    "Distilling",
    "Reticulating",
    "Calibrating",
    "Forging",
    "Weaving",
    "Spinning",
    "Hatching",
    "Plotting",
    "Scheming",
    "Divining",
    "Channeling",
    "Summoning",
    "Crafting",
    "Polishing",
    "Tuning",
    "Wiring",
    "Stitching",
    "Composing",
    "Drafting",
    "Mulling",
    "Ruminating",
    "Cogitating",
    "Processing",
    "Calculating",
    "Iterating",
    "Pondering",
    "Deliberating",
    "Whirring",
    "Buzzing",
    "Humming",
    "Simmering",
    "Bubbling",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PressKind {
    ExitCtrlC,
    ExitCtrlD,
    ClearInput,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Press {
    pub kind: PressKind,
    pub at: Instant,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Thinking {
    pub text: String,
    pub started: Instant,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentJob {
    pub id: String,
    pub agent_type: String,
    pub desc: String,
    pub state: String,
    pub tool_calls: u32,
    pub tokens: u64,
    pub started: Instant,
    pub ended: Option<Instant>,
}

impl AgentJob {
    pub fn running(&self) -> bool {
        self.state == "running"
    }

    pub fn settle(&mut self, now: Instant) {
        if !self.running() && self.ended.is_none() {
            self.ended = Some(now);
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TaskRow {
    pub entry: TaskEntry,
    pub done_at: Option<Instant>,
}

pub const TASK_DONE_TTL: Duration = Duration::from_secs(30);
pub const OFFERS_REFRESH_INTERVAL: Duration = Duration::from_secs(60);
pub const WAITING_FOR_OFFERS: &str = "Waiting for the model list to finish downloading…";

impl TaskRow {
    pub fn visible(&self, now: Instant) -> bool {
        match self.entry.status.as_str() {
            "pending" | "in_progress" => true,
            "completed" => self
                .done_at
                .is_some_and(|at| now.saturating_duration_since(at) <= TASK_DONE_TTL),
            _ => false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LiveCard {
    pub id: String,
    pub name: String,
    pub input: String,
    pub progress: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Generating {
    pub work: Work,
    pub started: Instant,
    pub verb: &'static str,
    pub waiting: Option<&'static str>,
    pub thinking: Option<Thinking>,
    pub current_tool: Option<String>,
    pub activity_reach: usize,
    pub tools: Vec<(String, String)>,
    pub stopping: Option<stopping::Stopping>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Work {
    Turn,
    Compaction,
    Shell,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Search {
    pub query: String,
    pub matched: Option<String>,
    pub skip: usize,
}

impl Search {
    pub fn line(&self) -> String {
        format!(
            "(reverse-search)`{}': {}",
            self.query,
            self.matched.as_deref().unwrap_or("")
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Queued {
    pub local: u64,
    pub text: String,
    pub sent: bool,
    pub input_id: Option<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoticeTone {
    Dim,
    Accent,
    Warn,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Notice {
    pub text: Cow<'static, str>,
    pub tone: NoticeTone,
}

impl Notice {
    fn dim(text: &'static str, width: usize) -> Self {
        Self {
            text: Cow::Borrowed(crate::text::truncate_to_width(text, width).trim_end()),
            tone: NoticeTone::Dim,
        }
    }
}

pub fn fit_notice(forms: Vec<String>, width: usize) -> String {
    use unicode_width::UnicodeWidthStr;
    let last = forms.len().saturating_sub(1);
    for (i, form) in forms.into_iter().enumerate() {
        if form.width() <= width {
            return form;
        }
        if i == last {
            return crate::text::truncate_to_width(&form, width)
                .trim_end()
                .to_string();
        }
    }
    String::new()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Phase {
    Input,
    Generating(Generating),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    Key(KeyEvent),
    Mouse(crossterm::event::MouseEvent),
    Paste(String),
    Copied(Option<crate::term::clipboard::CopyNotice>),
    Edited {
        target: terminal::EditTarget,
        outcome: terminal::EditOutcome,
    },
    Resize(u16, u16),
    Focus(bool),
    Share(attach::Answer),
    Tick,
    Kernel(KernelMsg),
    TaskList(String),
    InputSubmitted {
        local: u64,
        input_id: Option<u64>,
        refused: Option<String>,
    },
    Rewound(Result<oversize::Rewound, String>),
    ShellDone(Result<String, String>),
    TerminalSetupDone(Result<String, String>),
    NewlineState(Option<crate::term::newline::Newline>),
    Feedback(feedback::Done),
    PermissionModeSet {
        mode: String,
        result: Result<(), String>,
    },
    AllowRulePersisted(Result<String, String>),
    AgentOutput {
        id: String,
        text: Result<String, String>,
    },
    AgentStopped {
        desc: String,
        result: Result<(), String>,
    },
    SessionCleared(Result<(), String>),
    BackgroundKilled(Result<usize, String>),
    CronDue(Result<Vec<String>, String>),
    SkillsBound(Result<String, String>),
    WakeupStopped(Result<crate::kernel::WakeupStop, String>),
    PermissionRulesUpdated(Result<(), String>),
    Offers(Result<String, String>, crate::kernel::ReadinessCheck),
    OffersAsked(Result<crate::kernel::OffersAsk, String>),
    OpenRouterStarted(Result<bool, String>),
    ModelSelected {
        commit: model_picker::Commit,
        result: Result<String, String>,
    },
    RunReverted {
        reverted: Option<String>,
        notices: Vec<String>,
        context: Option<calls::ContextReading>,
    },
    SessionTitle {
        epoch: u64,
        title: Option<Option<String>>,
    },
    SessionRenamed {
        active_match: bool,
        result: Result<String, String>,
    },
    FolderSwitched {
        folder_label: String,
        target: crate::kernel::OpenTarget,
        result: Result<Box<SwitchedFolder>, String>,
    },
    KernelReply {
        ask: calls::Ask,
        result: Result<crate::kernel::Reply, String>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SwitchedFolder {
    pub start_model_source: Option<crate::route::start::StartModelSource>,
    pub has_endpoint_override: bool,
    pub info: SessionInfo,
    pub messages: Vec<SavedMessage>,
    pub deferred_target: Option<crate::kernel::OpenTarget>,
    pub permission_places: settings::PermissionPlaces,
    pub route: Option<crate::route::RouteSummary>,
    pub offer_in_use: Option<String>,
    pub failure_route: Option<next_step::Route>,
    pub offers_json: Option<String>,
    pub skills_bound: Option<Result<String, String>>,
    pub goal_json: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Effect {
    Redraw,
    RedrawNow,
    ClearAndRedraw,
    Quit,
    RunInput(String),
    RunMacro(String),
    SubmitInput {
        local: u64,
        text: String,
    },
    RunShell(String),
    TerminalSetup(Vec<String>),
    AskNewlineState,
    Feedback(feedback::Job),
    SetPermissionMode(String),
    PersistAllowRule {
        places: settings::PermissionPlaces,
        rule: String,
    },
    FetchAgentOutput(String),
    StopAgent {
        id: String,
        desc: String,
    },
    KillBackground,
    TakeDue,
    StopWakeup,
    RefreshOffers,
    RefreshOpenRouter(openrouter::Trigger),
    MarkUnbound(String),
    OpenUrl(String),
    RunFinished,
    InterviewFinished,
    CompactFinished,
    ShellFinished,
    AfterFrame(Box<Effect>),
    UpdatePermissionRules {
        places: settings::PermissionPlaces,
        session: crate::kernel::PermissionRules,
    },
    LoadOffers,
    SelectOffer(model_picker::Commit),
    Kernel(calls::Ask),
    Abort,
    Answer(UiResponse),
    NewSession,
    ListAllSessions {
        seq: u64,
        query: crate::kernel::SessionListQuery,
    },
    SwitchFolder {
        folder: String,
        folder_label: String,
        target: crate::kernel::OpenTarget,
    },
    PollEvents,
    KernelAdvance,
    RefreshTasks,
    WriteStderr(String),
    Panic,
    Suspend,
    ExternalEdit {
        target: terminal::EditTarget,
        text: String,
    },
    CopySelection(terminal::Selection),
    CopyText(String),
    PasteClipboard,
    Share(attach::Act),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EffortSetting {
    Default,
    Level(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PendingEffort {
    Queued(String),
    AfterSwitch(String),
    AfterSwitchOffers(String),
}

impl PendingEffort {
    pub fn into_raw(self) -> String {
        match self {
            Self::Queued(raw) | Self::AfterSwitch(raw) | Self::AfterSwitchOffers(raw) => raw,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WaitStatus {
    pub seq: u64,
    pub kind: WaitNoticeKind,
    pub elapsed_ms: u64,
    pub outage_elapsed_ms: u64,
    pub remaining_delay_ms: u64,
    pub attempt: u32,
    pub max: u32,
    pub last_tick: Instant,
}

pub fn format_short_duration(ms: u64) -> String {
    let total_secs = ms / 1000;
    if total_secs < 60 {
        return crate::l10n::wait_dur_secs(&total_secs);
    }
    let mins = total_secs / 60;
    let secs = total_secs % 60;
    if mins < 60 {
        if secs == 0 {
            return crate::l10n::wait_dur_mins(&mins);
        }
        return crate::l10n::wait_dur_mins_secs(&mins, &secs);
    }
    let hours = mins / 60;
    let rem_mins = mins % 60;
    if rem_mins == 0 {
        crate::l10n::wait_dur_hours(&hours)
    } else {
        crate::l10n::wait_dur_hours_mins(&hours, &rem_mins)
    }
}

fn format_prose_duration(ms: u64) -> String {
    if ms >= 60_000 {
        let mins = (ms + 30_000) / 60_000;
        crate::l10n::wait_prose_minutes(mins)
    } else {
        let secs = ((ms + 500) / 1_000).max(1);
        if secs >= 60 {
            crate::l10n::wait_prose_minutes(1)
        } else {
            crate::l10n::wait_prose_seconds(secs)
        }
    }
}

fn extract_proxy_env_var<'a>(message: &'a str, prefix: &str) -> Option<&'a str> {
    let rest = message.strip_prefix(prefix)?;
    let end = rest.find([';', ' ']).unwrap_or(rest.len());
    let candidate = &rest[..end];
    if candidate.is_empty() {
        return None;
    }
    let valid = candidate
        .bytes()
        .enumerate()
        .all(|(i, b)| b == b'_' || b.is_ascii_alphabetic() || (i > 0 && b.is_ascii_digit()));
    valid.then_some(candidate)
}

fn bad_network_stop_notice(error: &ModelError) -> Option<String> {
    let has_duration = error.elapsed_ms >= 1_000;
    match error.code.as_deref() {
        Some("dns_lookup_failed") => {
            return Some(if has_duration {
                let duration = format_prose_duration(error.elapsed_ms);
                crate::l10n::stop_dns_lookup_failed_elapsed(&duration)
            } else {
                crate::l10n::stop_dns_lookup_failed().to_string()
            });
        }
        Some("connection_refused") => {
            return Some(if has_duration {
                let duration = format_prose_duration(error.elapsed_ms);
                crate::l10n::stop_connection_refused_elapsed(&duration)
            } else {
                crate::l10n::stop_connection_refused().to_string()
            });
        }
        Some("endpoint_unreachable") => {
            return Some(if has_duration {
                let duration = format_prose_duration(error.elapsed_ms);
                crate::l10n::stop_endpoint_unreachable_elapsed(&duration)
            } else {
                crate::l10n::stop_endpoint_unreachable().to_string()
            });
        }
        Some("connection_interrupted") => {
            return Some(if has_duration {
                let duration = format_prose_duration(error.elapsed_ms);
                crate::l10n::stop_connection_interrupted_elapsed(&duration)
            } else {
                crate::l10n::stop_connection_interrupted().to_string()
            });
        }
        Some("invalid_endpoint_url") => {
            return Some(crate::l10n::stop_invalid_endpoint_url().to_string());
        }
        Some("connection_blocked") => {
            return Some(crate::l10n::stop_connection_blocked().to_string());
        }
        Some("network_resources_exhausted") => {
            return Some(crate::l10n::stop_network_resources_exhausted().to_string());
        }
        Some("tls_handshake_dropped") => {
            return Some(if has_duration {
                let duration = format_prose_duration(error.elapsed_ms);
                crate::l10n::stop_tls_handshake_dropped_elapsed(&duration)
            } else {
                crate::l10n::stop_tls_handshake_dropped().to_string()
            });
        }
        Some("tls_handshake_failed") => {
            return Some(if has_duration {
                let duration = format_prose_duration(error.elapsed_ms);
                crate::l10n::stop_tls_handshake_failed_elapsed(&duration)
            } else {
                crate::l10n::stop_tls_handshake_failed().to_string()
            });
        }
        Some("tls_certificate_failed") => {
            return Some(crate::l10n::stop_tls_certificate_failed().to_string());
        }
        Some("proxy_unreachable") => {
            return Some(
                match extract_proxy_env_var(
                    &error.message,
                    "Could not connect to the proxy configured in ",
                ) {
                    Some(var) if has_duration => {
                        let duration = format_prose_duration(error.elapsed_ms);
                        crate::l10n::stop_proxy_unreachable_elapsed(&duration, &var)
                    }
                    Some(var) => crate::l10n::stop_proxy_unreachable(&var),
                    None if has_duration => {
                        let duration = format_prose_duration(error.elapsed_ms);
                        crate::l10n::stop_proxy_unreachable_generic_elapsed(&duration)
                    }
                    None => crate::l10n::stop_proxy_unreachable_generic().to_string(),
                },
            );
        }
        Some("invalid_proxy_url") => {
            return Some(
                match extract_proxy_env_var(
                    &error.message,
                    "The proxy address configured in ",
                ) {
                    Some(var) => crate::l10n::stop_proxy_invalid_url(&var),
                    None => crate::l10n::stop_proxy_invalid_url_generic().to_string(),
                },
            );
        }
        _ => {}
    }
    let headline = match error.category.as_str() {
        "connection" => {
            let duration = format_prose_duration(error.elapsed_ms);
            crate::l10n::stop_bad_net_connection(&duration)
        }
        "timeout" if error.code.as_deref() == Some("response_head_timeout") => {
            let attempts = u64::from(error.attempts.unwrap_or(1).max(1));
            let tries = crate::l10n::wait_prose_tries(attempts);
            let duration = format_prose_duration(error.elapsed_ms);
            crate::l10n::stop_bad_net_head_timeout(&tries, &duration)
        }
        "unexpected_html" => crate::l10n::stop_bad_net_html().to_string(),
        _ => return None,
    };
    Some(if error.message.is_empty() {
        headline
    } else {
        format!(
            "{headline}\n{}",
            crate::l10n::api_error_origin(&error.message)
        )
    })
}

pub struct UiState {
    pub transcript: Transcript,
    pub composer: Composer,
    pub history: Vec<String>,
    pub history_pos: Option<usize>,
    pub history_browsing: bool,
    pub history_stash: String,
    pub history_stash_menu_dismissed: Option<String>,
    pub history_gen: u64,
    pub width: u16,
    pub height: u16,
    pub phase: Phase,
    pub dialog: Option<Dialog>,
    pub press: Option<Press>,
    pub forced_exit: bool,
    pub usage: Usage,
    pub info: SessionInfo,
    pub clock: Instant,
    pub verb_seed: u64,
    pub verb_clock: bool,
    pub cron_poll: bool,
    pub cron_checked: Option<Instant>,
    pub pending_cron: std::collections::VecDeque<String>,
    pub wakeup_stop_owed: bool,
    pub listing: Option<openrouter::ListNote>,
    pub offers_awaited: gateway_list::Awaited,
    pub offers_wait_shown: bool,
    pub offers_refreshed_at: Option<Instant>,
    pub gateway_list: gateway_list::GatewayList,
    pub queued: Vec<Queued>,
    pub next_local: u64,
    pub debug_keys: bool,
    pub newline: crate::term::newline::NewlineHint,
    pub segment_cell: Option<usize>,
    pub continue_cell: Option<usize>,
    pub tool_cells: HashMap<String, usize>,
    pub live_cards: Vec<LiveCard>,
    pub spinner_fed: bool,
    pub discarded_segment: bool,
    pub wait_status: Option<WaitStatus>,
    pub last_wait_seq: u64,
    pub model_error: Option<ModelError>,
    pub run_draft: Option<String>,
    pub feedback: feedback::Feedback,
    pub failure_route: Option<next_step::Route>,
    pub verbose: bool,
    pub agents: Vec<AgentJob>,
    pub tasks: Vec<TaskRow>,
    pub task_list_visible: bool,
    pub in_tmux: bool,
    pub hyperlinks: bool,
    pub menu_sel: usize,
    pub menu_frame: complete::MenuFrame,
    pub menu_dismissed: Option<String>,
    pub paste_hint: bool,
    pub help_open: bool,
    pub search: Option<Search>,
    pub state_root: Option<std::path::PathBuf>,
    pub shell_mode: bool,
    pub gate: gate::Gate,
    pub answer_timing: gate::Timing,
    pub permission_places: settings::PermissionPlaces,
    pub session_rules: crate::kernel::PermissionRules,
    pub rules_dirty: bool,
    pub switcher: agents::AgentSwitcher,
    pub picker: Option<model_picker::Picker>,
    pub offer_in_use: Option<String>,
    pub help_dialog: Option<help::HelpDialog>,
    pub skills_dialog: Option<skills::SkillsDialog>,
    pub resume_picker: Option<sessions::Picker>,
    pub warning_after_resume: Option<String>,
    pub start: load_failure::Start,
    pub login_dialog: Option<login::LoginDialog>,
    pub metask_dialog: Option<metask::MetaskDialog>,
    pub metask_kept: Option<metask::KeptBox>,
    pub teamwork: Option<teamwork::Pending>,
    pub teamwork_board: Option<teamwork::Board>,
    pub skill_catalog: Option<skills::BoundCatalog>,
    pub skills_unbound: Option<String>,
    pub skill_rows: Vec<complete::SlashCmd>,
    pub preview: u64,
    pub slash_rows: Vec<complete::SlashCmd>,
    pub viewer: Option<viewer::Viewer>,
    pub viewer_debounce: viewer::Debounce,
    pub ctrl_x: bool,
    pub loop_remaining: Option<u32>,
    pub goal_status: Option<String>,
    pub session_title: Option<String>,
    pub auto_title_pending: bool,
    pub auto_title_armed_at: Option<Instant>,
    pub auto_title_polled_at: Option<Instant>,
    pub auto_title_ever_armed: bool,
    pub pending_resume: Option<(u64, crate::kernel::OpenTarget)>,
    pub pending_folder_switch: Option<(u64, String, String, crate::kernel::OpenTarget)>,
    pub session_epoch: u64,
    pub effort: Option<String>,
    pub effort_levels: Option<Vec<String>>,
    pub remembered_efforts: BTreeMap<model_picker::ModelKey, String>,
    pub current_offer: Option<model_picker::Offer>,
    pub queued_commit: Option<model_picker::Commit>,
    pub pending_effort: Option<PendingEffort>,
    pub stale_kernel_offer: Option<String>,
    queued_switch_pending: bool,
    pub start_model_source: Option<crate::route::start::StartModelSource>,
    pub has_endpoint_override: bool,
    pub user_switched_model: bool,
    pub pending_retired_switch: Option<retired_model::PendingSwitch>,
    pub retired_notices_shown: HashSet<String>,
    pub deferred_goal_after_run: Option<bool>,
    pub pending_skill_changes: Vec<(String, skills::SkillState)>,
    pub credential_label: Option<String>,
    pub metask_sign_in: bool,
    pub metask_refused: bool,
    pub route_provider: Option<String>,
    pub route_model: Option<model_picker::ModelKey>,
    pub route_endpoint: Option<String>,
    pub context_tokens: u64,
    pub context_window: Option<u64>,
    pub skill_count: Option<usize>,
    pub transcript_on: bool,
    pub kitty: bool,
    pub ctrl_enter_works: bool,
    pub additional_dirs: Vec<String>,
    pub cli_additional_dirs: Vec<String>,
    pub theme: crate::view::theme::Theme,
    pub mouse: bool,
    pub right_click_pastes: bool,
    pub local_windows_clipboard: bool,
    pub selection: Option<terminal::SelectionState>,
    pub copied: Option<crate::term::clipboard::CopyNotice>,
    pub pending_mode: Option<String>,
    pub mcp: mcp::Watch,
    pub forget_fill: Option<(Instant, String)>,
    pub key_repeat: bool,
    pub session_pastes: Vec<usize>,
    pub share: attach::Share,
    pub unsupported_proxy_noticed: bool,
    pub proxy_env_override: Option<Vec<(String, String)>>,
}

impl UiState {
    pub fn new(info: SessionInfo, width: u16, height: u16) -> Self {
        let mut state = Self {
            transcript: Transcript::new(),
            composer: Composer::new(),
            history: Vec::new(),
            history_pos: None,
            history_browsing: false,
            history_stash: String::new(),
            history_stash_menu_dismissed: None,
            history_gen: 0,
            width,
            height,
            phase: Phase::Input,
            dialog: None,
            press: None,
            forced_exit: false,
            usage: Usage::default(),
            info,
            clock: Instant::now(),
            verb_seed: 0,
            verb_clock: false,
            cron_poll: false,
            cron_checked: None,
            pending_cron: std::collections::VecDeque::new(),
            wakeup_stop_owed: false,
            listing: None,
            offers_awaited: gateway_list::Awaited::Nothing,
            offers_wait_shown: false,
            offers_refreshed_at: None,
            gateway_list: gateway_list::GatewayList::default(),
            queued: Vec::new(),
            next_local: 1,
            debug_keys: false,
            newline: crate::term::newline::NewlineHint::default(),
            segment_cell: None,
            continue_cell: None,
            tool_cells: HashMap::new(),
            live_cards: Vec::new(),
            spinner_fed: false,
            discarded_segment: false,
            wait_status: None,
            last_wait_seq: 0,
            model_error: None,
            run_draft: None,
            feedback: feedback::Feedback::from_env(),
            failure_route: None,
            verbose: false,
            agents: Vec::new(),
            tasks: Vec::new(),
            task_list_visible: true,
            in_tmux: false,
            hyperlinks: false,
            menu_sel: 0,
            menu_frame: complete::MenuFrame::Closed,
            menu_dismissed: None,
            paste_hint: false,
            help_open: false,
            search: None,
            state_root: None,
            shell_mode: false,
            gate: gate::Gate::new(gate::Timing::INTERACTIVE),
            answer_timing: gate::Timing::INTERACTIVE,
            permission_places: settings::PermissionPlaces::default(),
            session_rules: crate::kernel::PermissionRules::default(),
            rules_dirty: false,
            switcher: agents::AgentSwitcher::default(),
            picker: None,
            offer_in_use: None,
            help_dialog: None,
            skills_dialog: None,
            resume_picker: None,
            warning_after_resume: None,
            start: load_failure::Start::default(),
            login_dialog: None,
            metask_dialog: None,
            metask_kept: None,
            teamwork: None,
            teamwork_board: None,
            skill_catalog: None,
            skills_unbound: None,
            skill_rows: Vec::new(),
            preview: 0,
            slash_rows: Vec::new(),
            viewer: None,
            viewer_debounce: viewer::Debounce::default(),
            ctrl_x: false,
            loop_remaining: None,
            goal_status: None,
            session_title: None,
            auto_title_pending: false,
            auto_title_armed_at: None,
            auto_title_polled_at: None,
            auto_title_ever_armed: false,
            pending_resume: None,
            pending_folder_switch: None,
            session_epoch: 0,
            effort: None,
            effort_levels: None,
            remembered_efforts: BTreeMap::new(),
            current_offer: None,
            queued_commit: None,
            pending_effort: None,
            stale_kernel_offer: None,
            queued_switch_pending: false,
            start_model_source: None,
            has_endpoint_override: false,
            user_switched_model: false,
            pending_retired_switch: None,
            retired_notices_shown: HashSet::new(),
            deferred_goal_after_run: None,
            pending_skill_changes: Vec::new(),
            credential_label: None,
            metask_sign_in: false,
            metask_refused: false,
            route_provider: None,
            route_model: None,
            route_endpoint: None,
            context_tokens: 0,
            context_window: None,
            skill_count: None,
            transcript_on: false,
            kitty: false,
            ctrl_enter_works: true,
            additional_dirs: Vec::new(),
            cli_additional_dirs: Vec::new(),
            theme: crate::view::theme::Theme::default(),
            mouse: false,
            right_click_pastes: false,
            local_windows_clipboard: false,
            selection: None,
            copied: None,
            pending_mode: None,
            mcp: mcp::Watch::default(),
            forget_fill: None,
            key_repeat: false,
            session_pastes: Vec::new(),
            share: attach::Share::default(),
            unsupported_proxy_noticed: false,
            proxy_env_override: None,
        };
        state.push_banner();
        state
    }

    pub fn proxy_env_var(&self, name: &str) -> Option<String> {
        if let Some(vars) = &self.proxy_env_override {
            return vars
                .iter()
                .rev()
                .find(|(k, _)| {
                    if cfg!(windows) {
                        k.eq_ignore_ascii_case(name)
                    } else {
                        k == name
                    }
                })
                .map(|(_, v)| v.clone());
        }
        std::env::var(name).ok()
    }

    pub fn set_unbound(&mut self, reminder: Option<String>) {
        if reminder.is_some() {
            self.forget_route();
        }
        self.info.unbound = reminder;
        self.info.started_without_metask_sign_in = false;
        self.info.model_choice_pending = false;
    }

    fn forget_route(&mut self) {
        self.offer_in_use = None;
        self.current_offer = None;
        self.effort = None;
        self.effort_levels = None;
        self.pending_effort = None;
        self.stale_kernel_offer = None;
        self.queued_switch_pending = false;
        self.deferred_goal_after_run = None;
        self.route_provider = None;
        self.route_model = None;
        self.route_endpoint = None;
        self.credential_label = None;
        self.metask_sign_in = false;
        self.failure_route = None;
        self.context_window = None;
        self.info.model.clear();
        self.info.model_line = startup::NOT_SET_LINE.to_string();
    }

    pub fn context_window(&self) -> Option<u64> {
        self.context_window.filter(|&w| w > 0).or_else(|| {
            self.current_offer
                .as_ref()
                .and_then(|o| o.context_window)
                .filter(|&w| w > 0)
        })
    }

    pub fn matches_active_model(&self, model: &str) -> bool {
        if model.is_empty() {
            return false;
        }
        self.info.model == model
            || self
                .route_model
                .as_ref()
                .is_some_and(|k| !k.model.is_empty() && k.model == model)
    }

    pub fn adopt_context(&mut self, reading: calls::ContextReading) -> bool {
        let mut changed = self.context_tokens != reading.estimated_tokens;
        self.context_tokens = reading.estimated_tokens;
        if let Some(window) = reading.window_tokens.filter(|&w| w > 0)
            && reading
                .model
                .as_deref()
                .is_some_and(|m| self.matches_active_model(m))
        {
            changed |= self.context_window != Some(window);
            self.context_window = Some(window);
        }
        changed
    }

    pub fn adopt_describe_context(&mut self, json: &str) -> bool {
        match calls::parse_context_reading(json) {
            Some(reading) => self.adopt_context(reading),
            None => false,
        }
    }

    pub fn current_model_key(&self) -> Option<model_picker::ModelKey> {
        self.route_model
            .clone()
            .or_else(|| self.current_offer.as_ref().map(model_picker::ModelKey::of))
    }

    pub fn is_metask_route(&self) -> bool {
        self.route_model
            .as_ref()
            .is_some_and(|k| k.provider.eq_ignore_ascii_case(crate::route::start::METASK))
            || self.metask_sign_in
    }

    pub fn current_effort_control(&self) -> Option<&model_picker::Control> {
        self.current_offer.as_ref().and_then(|offer| {
            offer
                .controls
                .iter()
                .find(|c| c.id == "reasoning_effort" && !c.values.is_empty())
        })
    }

    pub fn remembered_effort_for_offer(&self, offer: &model_picker::Offer) -> Option<String> {
        let wanted = self
            .remembered_efforts
            .get(&model_picker::ModelKey::of(offer))?;
        let spec = offer.controls.iter().find(|c| c.id == "reasoning_effort")?;
        spec.values
            .iter()
            .find(|v| v.eq_ignore_ascii_case(wanted))
            .cloned()
    }

    pub fn push_banner(&mut self) {
        let title = format!(" metacodes v{} ", self.info.version);
        let mut lines = vec![self.info.model_line.clone(), self.info.cwd.clone()];
        lines.extend(self.info.banner_alerts.iter().cloned());
        self.transcript.push_cell(Cell::banner(&title, &lines));
    }

    pub fn transcript_height(&self) -> u16 {
        view::layout(self).transcript.height
    }

    pub fn is_generating(&self) -> bool {
        matches!(self.phase, Phase::Generating(_))
    }

    pub fn is_compacting(&self) -> bool {
        matches!(&self.phase, Phase::Generating(g) if g.work == Work::Compaction)
    }

    pub fn is_running_shell(&self) -> bool {
        matches!(&self.phase, Phase::Generating(g) if g.work == Work::Shell)
    }

    pub fn awaiting_post_switch_effort(&self) -> bool {
        !self.is_generating() && self.pending_effort.is_some()
    }

    pub fn press_active(&self, kind: PressKind) -> bool {
        matches!(self.press, Some(p) if p.kind == kind && self.clock.duration_since(p.at) < DOUBLE_PRESS)
    }

    pub fn exit_hint(&self) -> Option<&'static str> {
        if self.share.saving {
            return Some(share_text::SAVING);
        }
        match self.press {
            Some(p) if self.press_active(p.kind) => match p.kind {
                PressKind::ExitCtrlC => Some(crate::l10n::exit_ctrl_c()),
                PressKind::ExitCtrlD => Some(crate::l10n::exit_ctrl_d()),
                PressKind::ClearInput => None,
            },
            _ => None,
        }
    }

    pub fn above_box_notice(&self) -> Option<Notice> {
        let width = usize::from(self.width);
        if self.press_active(PressKind::ClearInput) {
            Some(Notice::dim(crate::l10n::hint_clear_esc(), width))
        } else if let Some(notice) = self.copied.filter(|_| !self.is_generating()) {
            Some(Notice {
                text: Cow::Owned(fit_notice(notice.forms(), width)),
                tone: if notice.warns() {
                    NoticeTone::Warn
                } else {
                    NoticeTone::Accent
                },
            })
        } else if self.paste_hint && !self.is_generating() {
            Some(Notice::dim(crate::l10n::hint_paste_y(), width))
        } else {
            let (key, reason) = self.newline.before_first_message()?;
            Some(Notice {
                text: Cow::Owned(fit_notice(view::newline_notice(key, reason), width)),
                tone: NoticeTone::Dim,
            })
        }
    }

    fn arm(&mut self, kind: PressKind) -> bool {
        if self.press_active(kind) {
            self.press = None;
            return true;
        }
        self.press = Some(Press {
            kind,
            at: self.clock,
        });
        false
    }

    pub fn start_generating(&mut self) {
        let verb = if self.verb_clock {
            verb_at(
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_millis() as u64)
                    .unwrap_or(0),
            )
        } else {
            let verb = VERBS[(self.verb_seed % VERBS.len() as u64) as usize];
            self.verb_seed = self.verb_seed.wrapping_add(1);
            verb
        };
        self.mcp.acknowledge();
        self.newline.first_message_sent = true;
        self.wait_status = None;
        self.last_wait_seq = 0;
        self.phase = Phase::Generating(Generating {
            work: Work::Turn,
            started: self.clock,
            verb,
            waiting: None,
            thinking: None,
            current_tool: None,
            activity_reach: 0,
            tools: Vec::new(),
            stopping: None,
        });
    }

    pub fn start_compacting(&mut self) {
        self.wait_status = None;
        self.last_wait_seq = 0;
        self.phase = Phase::Generating(Generating {
            work: Work::Compaction,
            started: self.clock,
            verb: COMPACTING_VERB,
            waiting: None,
            thinking: None,
            current_tool: None,
            activity_reach: 0,
            tools: Vec::new(),
            stopping: None,
        });
    }

    pub fn start_shell(&mut self) {
        self.wait_status = None;
        self.last_wait_seq = 0;
        self.phase = Phase::Generating(Generating {
            work: Work::Shell,
            started: self.clock,
            verb: SHELL_VERB,
            waiting: Some(SHELL_VERB),
            thinking: None,
            current_tool: None,
            activity_reach: 0,
            tools: Vec::new(),
            stopping: None,
        });
    }

    fn activity_reach_now(&self) -> usize {
        self.transcript.display_lines(self.width) + usize::from(view::activity_rows(self))
    }

    pub fn hold_activity(&mut self) {
        if !self.is_generating() {
            return;
        }
        let reach = self.activity_reach_now();
        if let Some(g) = self.generating_mut() {
            g.activity_reach = g.activity_reach.max(reach);
        }
    }

    fn release_activity(&mut self) {
        let reach = self.activity_reach_now();
        if let Some(g) = self.generating_mut() {
            g.activity_reach = reach;
        }
    }

    fn panels(&self) -> (agents::AgentView, bool, bool) {
        (
            self.switcher.view,
            self.task_list_visible,
            self.teamwork_board.is_some(),
        )
    }

    fn generating_mut(&mut self) -> Option<&mut Generating> {
        match &mut self.phase {
            Phase::Generating(g) => Some(g),
            Phase::Input => None,
        }
    }

    pub fn push_history(&mut self, text: &str) {
        if crate::composer::history::append(&mut self.history, text) {
            self.history_gen = self.history_gen.wrapping_add(1);
        }
        self.history_pos = None;
        self.history_browsing = false;
        self.history_stash_menu_dismissed = None;
    }

    pub fn is_steerable(&self, text: &str) -> bool {
        !self.is_compacting()
            && !self.is_running_shell()
            && steerable(text, |name| registered(self, name))
    }

    fn collapse_thinking(&mut self) {
        let clock = self.clock;
        let Some(thinking) = self.generating_mut().and_then(|g| g.thinking.take()) else {
            return;
        };
        let ms = clock.duration_since(thinking.started).as_millis() as u64;
        let secs = ((ms + 500) / 1000).max(1);
        self.transcript.push(
            CellKind::Thinking,
            &crate::l10n::thinking_thought_for(&secs),
        );
    }

    pub fn echo_user(&mut self, text: &str) {
        self.transcript.push(CellKind::User, text);
        self.transcript.scroll_to_bottom();
    }

    pub fn push_result(&mut self, text: &str) {
        self.transcript.push(CellKind::CommandResult, text);
    }

    pub fn is_dragging_selection(&self) -> bool {
        self.selection
            .as_ref()
            .is_some_and(terminal::SelectionState::is_dragging)
    }

    pub fn has_kept_selection(&self) -> bool {
        self.selection
            .as_ref()
            .is_some_and(terminal::SelectionState::is_kept)
    }

    pub fn clear_kept_selection(&mut self) -> bool {
        if self.has_kept_selection() {
            self.selection = None;
            true
        } else {
            false
        }
    }

    fn card_signature(&self) -> OverlaySignature {
        match view::readonly::lines(self, self.width) {
            Some(lines) => OverlaySignature::Card(lines.iter().map(ToString::to_string).collect()),
            None => OverlaySignature::None,
        }
    }

    fn overlay_signature(&self) -> OverlaySignature {
        if let Some(dialog) = &self.dialog {
            return OverlaySignature::Dialog(dialog.clone());
        }
        if self.help_dialog.is_some() {
            return OverlaySignature::Help;
        }
        if let Some(dialog) = &self.login_dialog {
            return OverlaySignature::Login {
                stage: dialog.stage,
                transcript: dialog.transcript.clone(),
                failure: dialog.failure.clone(),
                refusal: dialog.refusal.clone(),
                accepts_paste: dialog.accepts_paste,
            };
        }
        if self.metask_kept.is_some() {
            return OverlaySignature::MetaskKept;
        }
        if let Some(dialog) = &self.metask_dialog {
            return OverlaySignature::Metask {
                stage: dialog.stage,
                transcript: dialog.transcript.clone(),
                failure: dialog.failure.clone(),
                refusal: dialog.refusal.clone(),
                offers: dialog.picker.offers.len(),
            };
        }
        if self.skills_dialog.is_some() {
            return OverlaySignature::Skills;
        }
        if let Some(picker) = &self.resume_picker {
            return OverlaySignature::Resume(Box::new(ResumeSignature {
                len: picker.sessions.len(),
                query: picker.query.clone(),
                sel: picker.sel,
                source: picker.source,
                sort: picker.sort,
                show_archived: picker.show_archived,
                renaming: picker.renaming.clone(),
                confirm_folder: picker.confirm_folder.clone(),
                notice: picker.notice.clone(),
                unlisted: picker.unlisted.clone(),
                start: self.start.clone(),
            }));
        }
        if self.teamwork.as_ref().is_some_and(|p| p.shows_dialog()) {
            return OverlaySignature::Teamwork;
        }
        if let Some(picker) = &self.picker {
            return OverlaySignature::Picker {
                status: picker.status,
                offers: picker.offers.len(),
                gateway: picker.gateway.clone(),
            };
        }
        self.card_signature()
    }

    fn selection_screen_signature(&self) -> Option<ScreenSignature> {
        if !self.has_kept_selection() {
            return None;
        }
        let thinking_len = match &self.phase {
            Phase::Generating(g) => g.thinking.as_ref().map(|t| t.text.len()),
            Phase::Input => None,
        };
        let footer_rows = if self.help_open {
            view::shortcut_lines(self.newline.current(), self.width).len()
        } else {
            1 + view::agents::switcher_lines(self, self.width).len()
        };
        Some(ScreenSignature {
            width: self.width,
            height: self.height,
            transcript_version: self.transcript.version(),
            transcript_anchor: self.transcript.anchor(),
            transcript_unseen: self.transcript.has_unseen(),
            viewer: self
                .viewer
                .as_ref()
                .map(|viewer| (viewer.doc.version(), viewer.top)),
            overlay: self.overlay_signature(),
            generating: self.is_generating(),
            thinking_len,
            live_cards: self
                .live_cards
                .iter()
                .map(|c| (c.id.clone(), c.progress.clone()))
                .collect(),
            queued: self.queued.len(),
            activity_rows: view::activity_lines(self, self.width).len(),
            footer_rows,
            agent_output: (self.switcher.view == agents::AgentView::Viewing)
                .then(|| self.switcher.output.clone())
                .flatten(),
            help_open: self.help_open,
            search_open: self.search.is_some(),
            composer_rows: self.composer.desired_height(view::input_width(self.width)),
            menu_rows: view::menu_lines(self, self.width).len(),
        })
    }
}

#[derive(PartialEq, Eq)]
struct ResumeSignature {
    len: usize,
    query: String,
    sel: usize,
    source: sessions::SourceTab,
    sort: sessions::SortOrder,
    show_archived: bool,
    renaming: Option<sessions::RenameDraft>,
    confirm_folder: Option<sessions::FolderSwitchConfirm>,
    notice: Option<String>,
    unlisted: Option<String>,
    start: load_failure::Start,
}

#[derive(PartialEq, Eq)]
enum OverlaySignature {
    None,
    Card(Vec<String>),
    Dialog(Dialog),
    Help,
    Login {
        stage: login::Stage,
        transcript: String,
        failure: String,
        refusal: String,
        accepts_paste: bool,
    },
    MetaskKept,
    Metask {
        stage: metask::Stage,
        transcript: String,
        failure: String,
        refusal: String,
        offers: usize,
    },
    Skills,
    Resume(Box<ResumeSignature>),
    Teamwork,
    Picker {
        status: model_picker::Status,
        offers: usize,
        gateway: gateway_list::Shown,
    },
}

#[derive(PartialEq, Eq)]
struct ScreenSignature {
    width: u16,
    height: u16,
    transcript_version: u64,
    transcript_anchor: Option<crate::transcript::Anchor>,
    transcript_unseen: bool,
    viewer: Option<(u64, Option<usize>)>,
    overlay: OverlaySignature,
    generating: bool,
    thinking_len: Option<usize>,
    live_cards: Vec<(String, Option<String>)>,
    queued: usize,
    activity_rows: usize,
    footer_rows: usize,
    agent_output: Option<(String, String)>,
    help_open: bool,
    search_open: bool,
    composer_rows: u16,
    menu_rows: usize,
}

fn redraws(fx: &[Effect]) -> bool {
    fx.iter().any(|e| {
        matches!(
            e,
            Effect::Redraw | Effect::RedrawNow | Effect::ClearAndRedraw | Effect::AfterFrame(_)
        )
    })
}

pub fn dispatch(state: &mut UiState, event: Event, now: Instant) -> Vec<Effect> {
    state.clock = now;
    let before = state.selection_screen_signature();
    let shown = (state.is_generating()
        && matches!(event, Event::Key(_) | Event::Mouse(_) | Event::Paste(_)))
    .then(|| (state.panels(), view::activity_rows(state)));
    let fx = dispatch_inner(state, event, now);
    let fx = if state.share.on {
        let fx = attach::without_session(state, fx);
        attach::settle_box(state);
        fx
    } else {
        fx
    };
    fit_page_rows(state);
    state.normalize_shell();
    state.settle_menu();
    if let Some((panels, rows)) = shown
        && state.panels() != panels
        && view::activity_rows(state) < rows
    {
        state.release_activity();
    }
    state.hold_activity();
    let mut fx = settle_offers_first(state, fx);
    if let Some(before) = before
        && state.selection_screen_signature() != Some(before)
        && state.clear_kept_selection()
        && !redraws(&fx)
    {
        fx.push(Effect::Redraw);
    }
    fx
}

pub fn fit_page_rows(state: &mut UiState) {
    use crate::view::model_picker::Options;
    use crate::view::model_picker::page_rows;
    let (width, height) = (state.width, state.height);
    if let Some(picker) = &mut state.picker {
        let rows = page_rows(picker, width, height, Options::standard(false, true));
        if rows != picker.page_rows {
            picker.set_page_rows(rows);
        }
    }
    if let Some(dialog) = &mut state.metask_dialog {
        let rows = page_rows(&dialog.picker, width, height, Options::login("", true));
        if rows != dialog.picker.page_rows {
            dialog.set_page_rows(rows);
        }
    }
}

fn waits_for_offers(effect: &Effect) -> bool {
    matches!(
        effect,
        Effect::Kernel(calls::Ask::Slot {
            slot: crate::kernel::Slot::AuthLogout | crate::kernel::Slot::LoginComplete,
            ..
        })
    )
}

fn changes_metask_sign_in(ask: &calls::Ask) -> bool {
    use crate::kernel::Slot;
    let calls::Ask::Slot { slot, request, .. } = ask else {
        return false;
    };
    match slot {
        Slot::LoginComplete => true,
        Slot::AuthLogout => serde_json::from_str::<serde_json::Value>(request)
            .ok()
            .and_then(|v| v["provider"].as_str().map(str::to_string))
            .is_none_or(|provider| provider == crate::route::start::METASK),
        _ => false,
    }
}

fn metask_sign_in_changed(state: &mut UiState) -> Vec<Effect> {
    retired_model::cancel_pending(state);
    state.retired_notices_shown.clear();
    state.gateway_list.sign_in_changed();
    state.offers_refreshed_at = None;
    state.offers_wait_shown = false;
    if !std::mem::take(&mut state.offers_awaited).any() {
        return Vec::new();
    }
    let mut fx = Vec::new();
    if state.picker.is_some() {
        fx.push(Effect::LoadOffers);
        fx.push(Effect::RefreshOffers);
    }
    fx
}

fn settle_offers_first(state: &mut UiState, fx: Vec<Effect>) -> Vec<Effect> {
    if fx.iter().any(|e| matches!(e, Effect::RefreshOffers)) {
        state.offers_awaited.request();
    }
    if !state.offers_awaited.any() || state.offers_wait_shown || !fx.iter().any(waits_for_offers) {
        return fx;
    }
    state.offers_wait_shown = true;
    state
        .transcript
        .push(CellKind::ResultDim, crate::l10n::model_waiting_offers());
    state.transcript.scroll_to_bottom();
    let mut held: Vec<Effect> = fx
        .into_iter()
        .map(|e| {
            if waits_for_offers(&e) {
                Effect::AfterFrame(Box::new(e))
            } else {
                e
            }
        })
        .collect();
    held.push(Effect::RedrawNow);
    held
}

fn is_paste_shortcut(state: &UiState, key: &KeyEvent) -> bool {
    state.local_windows_clipboard
        && key.kind != KeyEventKind::Release
        && key.modifiers == KeyModifiers::CONTROL
        && matches!(key.code, KeyCode::Char('v' | 'V'))
        && state.viewer.is_none()
        && state.help_dialog.is_none()
        && state.metask_kept.is_none()
        && state.switcher.view == agents::AgentView::Closed
}

fn dispatch_inner(state: &mut UiState, event: Event, now: Instant) -> Vec<Effect> {
    match event {
        Event::Key(key) => {
            let paste_shortcut = is_paste_shortcut(state, &key);
            let key = crate::composer::normalize_key(key);
            let cleared = if key.kind != KeyEventKind::Release {
                state.copied = None;
                if key.code == KeyCode::Enter && key.modifiers.contains(KeyModifiers::SHIFT) {
                    state.newline.shift_enter_works = true;
                }
                state.clear_kept_selection()
            } else {
                false
            };
            if paste_shortcut {
                let mut fx = settle_burst(state, now);
                fx.push(Effect::PasteClipboard);
                if cleared {
                    fx.push(Effect::Redraw);
                }
                return fx;
            }
            state.key_repeat = key.kind == KeyEventKind::Repeat;
            let mut fx = dispatch_key(state, key, now);
            state.key_repeat = false;
            if cleared && !redraws(&fx) {
                fx.push(Effect::Redraw);
            }
            fx
        }
        Event::Mouse(ev) => terminal::mouse(state, ev),
        Event::Copied(notice) => terminal::copied(state, notice),
        Event::Edited { target, outcome } => terminal::edited(state, target, outcome),
        Event::Paste(text) => {
            let mut text = paste::without_escapes(text);
            state.press = None;
            let cleared = state.clear_kept_selection();
            if state.viewer.is_some() {
            } else if let Some(dialog) = &mut state.dialog {
                if !dialog.paste(&text) {
                    state.gate.close(now);
                }
            } else if state.help_dialog.is_some() {
            } else if state.resume_picker.is_some() {
                let mut fx = sessions::paste(state, &text);
                if cleared && !redraws(&fx) {
                    fx.push(Effect::Redraw);
                }
                return fx;
            } else if let Some(dialog) = &mut state.login_dialog {
                let action = dialog.paste(&text);
                calls::scrub(&mut text);
                let mut fx = login_flow::apply(state, action);
                if cleared && !redraws(&fx) {
                    fx.push(Effect::Redraw);
                }
                return fx;
            } else if state.metask_kept.is_some() {
                calls::scrub(&mut text);
            } else if let Some(dialog) = &mut state.metask_dialog {
                let action = dialog.paste(&text);
                calls::scrub(&mut text);
                let mut fx = metask::apply(state, action);
                if cleared && !redraws(&fx) {
                    fx.push(Effect::Redraw);
                }
                return fx;
            } else if let Some(dialog) = &mut state.skills_dialog {
                dialog.paste(&text);
            } else if teamwork::paste(state, &text) {
            } else if let Some(picker) = &mut state.picker {
                picker.on_paste(&text);
            } else if state.search.is_some() {
                search_append(state, &text);
            } else if attach::takes_paste(state) {
                return attach::pasted(state, paste::with_line_feeds(text));
            } else if state.switcher.view != agents::AgentView::Closed {
            } else {
                let text = paste::with_line_feeds(text);
                let stored = store_large(state, &text);
                let mut fx = settle_burst(state, now);
                match stored {
                    Some(placeholder) => {
                        composer_step(state, |c| c.handle_placeholder(placeholder, now))
                    }
                    None => composer_step(state, |c| c.handle_paste(text, now)),
                }
                state.history_browsing = false;
                state.menu_sel = 0;
                fx.push(Effect::Redraw);
                return fx;
            }
            vec![Effect::Redraw]
        }
        Event::Resize(width, height) => {
            state.clear_kept_selection();
            let content_was = state.transcript.display_lines(state.width);
            state.width = width;
            state.height = height;
            let room = usize::from(view::activity_room(state));
            let content = state.transcript.display_lines(width);
            if let Some(g) = state.generating_mut() {
                g.activity_reach = content + g.activity_reach.saturating_sub(content_was).min(room);
            }
            if let Some(viewer) = &mut state.viewer {
                viewer.resize(width);
            }
            if state.dialog.is_some() {
                state.gate.close(now);
            }
            fit_page_rows(state);
            vec![Effect::Redraw]
        }
        Event::KernelReply { ask, result } => {
            let mut fx = if changes_metask_sign_in(&ask) {
                metask_sign_in_changed(state)
            } else {
                Vec::new()
            };
            fx.extend(calls::reply(state, ask, result));
            fx
        }
        Event::OffersAsked(asked) => match asked {
            Ok(ask) => {
                state.offers_awaited = gateway_list::Awaited::Answer(ask);
                Vec::new()
            }
            Err(err) => offers_refreshed(state, Err(err)),
        },
        Event::Focus(focused) => attach::focus(state, focused),
        Event::Share(answer) => attach::answered(state, answer),
        Event::Tick => {
            if let Some(ws) = state.wait_status.as_mut() {
                let dt_ms = now
                    .saturating_duration_since(ws.last_tick)
                    .as_millis()
                    .min(1_500) as u64;
                ws.last_tick = now;
                ws.elapsed_ms = ws.elapsed_ms.saturating_add(dt_ms);
                if ws.kind == WaitNoticeKind::Unreachable {
                    ws.outage_elapsed_ms = ws.outage_elapsed_ms.saturating_add(dt_ms);
                }
                ws.remaining_delay_ms = ws.remaining_delay_ms.saturating_sub(dt_ms);
            }
            state.viewer_debounce.note_idle();
            let mut fx = attach::tick(state);
            if state.dialog.is_some()
                && let Some(key) = state.gate.release(now)
            {
                fx.extend(dialog_key(state, key, now));
            }
            fx.extend(login_flow::tick(state));
            fx.extend(metask::tick(state));
            fx.extend(teamwork::tick(state));
            if takes_queued(state) {
                fx.extend(submit_next_queued(state));
            }
            let idle = takes_wakeups(state);
            let poll_due = state
                .cron_checked
                .is_none_or(|at| now.saturating_duration_since(at) >= CRON_POLL);
            if state.wakeup_stop_owed {
                if !state.is_generating() && poll_due {
                    state.cron_checked = Some(now);
                    fx.push(Effect::StopWakeup);
                }
            } else if idle && !state.pending_cron.is_empty() {
                if !state.share.on {
                    fx.extend(fire_next_wakeup(state));
                }
            } else if state.cron_poll
                && poll_due
                && state.pending_cron.is_empty()
                && may_take_wakeups(state)
            {
                state.cron_checked = Some(now);
                fx.push(Effect::TakeDue);
            }
            if state.auto_title_pending {
                let expired = state.auto_title_armed_at.is_some_and(|armed| {
                    now.saturating_duration_since(armed) > AUTO_TITLE_POLL_WINDOW
                });
                if expired {
                    state.auto_title_pending = false;
                    state.auto_title_armed_at = None;
                    state.auto_title_polled_at = None;
                } else if !state.is_generating()
                    && state.auto_title_polled_at.is_none_or(|at| {
                        now.saturating_duration_since(at) >= AUTO_TITLE_POLL_INTERVAL
                    })
                {
                    state.auto_title_polled_at = Some(now);
                    fx.push(Effect::PollEvents);
                }
            }
            fx.extend(mcp::tick(state, now));
            match composer_step(state, |c| c.flush_paste_burst_if_due(now)) {
                Flushed::Idle => {}
                Flushed::Changed => {
                    state.menu_sel = 0;
                    fx.push(Effect::Redraw);
                }
                Flushed::Submitted(text) => fx.extend(submit_composed(state, text)),
            }
            if let Some(p) = state.press
                && !state.press_active(p.kind)
            {
                state.press = None;
                fx.push(Effect::Redraw);
            }
            if state.is_generating() || panel_ticking(state) {
                fx.push(Effect::Redraw);
            }
            if state.switcher.view == agents::AgentView::Viewing
                && let Some(id) = state.switcher.viewing_id.clone()
            {
                fx.push(Effect::FetchAgentOutput(id));
            }
            if !fx.iter().any(attach::begins_work) {
                fx.extend(attach::ask_for_handoff(state));
            }
            fx
        }
        Event::Kernel(msg) => dispatch_kernel(state, msg),
        Event::InputSubmitted {
            local,
            refused: Some(detail),
            ..
        } => oversize::input_refused(state, local, &detail),
        Event::Rewound(result) => oversize::rewound(state, result),
        Event::InputSubmitted {
            local, input_id, ..
        } => {
            let mut changed = false;
            if let Some(q) = state.queued.iter_mut().find(|q| q.local == local) {
                let sent = input_id.is_some();
                changed = q.sent != sent;
                q.input_id = input_id;
                q.sent = sent;
            }
            if changed {
                vec![Effect::Redraw]
            } else {
                Vec::new()
            }
        }
        Event::AgentOutput { id, text } => {
            match text {
                Ok(text) if text.is_empty() => {}
                Ok(text) => state.switcher.output = Some((id, text)),
                Err(err) => {
                    if state
                        .switcher
                        .output
                        .as_ref()
                        .is_none_or(|(shown, _)| shown != &id)
                    {
                        state.switcher.output = Some((id, format!("[{err}]")));
                    }
                }
            }
            vec![Effect::Redraw]
        }
        Event::Offers(json, readiness) => {
            let mut reconcile = Vec::new();
            if let Ok(j) = &json {
                reports::adopt_offers(state, j);
                reconcile = reports::reconcile_current_offer(state);
            }
            let shown = state
                .gateway_list
                .shown(&readiness, state.offers_awaited.any());
            if let Some(picker) = &mut state.picker {
                picker.gateway = shown;
                let offers = match picker.set_readiness(readiness) {
                    Err(reason) => Err(reason),
                    Ok(()) => json.map(|j| model_picker::parse_offers(&j)),
                };
                picker.adopt(offers);
                if picker.none_configured() {
                    let local = picker.local_config.clone();
                    state.picker = None;
                    nothing_to_pick(state, local.as_deref());
                }
            }
            let mut fx = vec![Effect::Redraw];
            fx.extend(reconcile);
            if let Some(PendingEffort::AfterSwitchOffers(raw)) = state
                .pending_effort
                .take_if(|p| matches!(p, PendingEffort::AfterSwitchOffers(_)))
            {
                if state.is_generating() {
                    state.pending_effort = Some(PendingEffort::Queued(raw));
                    state.deferred_goal_after_run = None;
                } else {
                    fx.extend(commands::effort::apply(state, &raw, true));
                    fx.extend(finish_post_switch_turn(state));
                }
            }
            fx
        }
        Event::OpenRouterStarted(result) => openrouter::started(state, result),
        Event::ModelSelected { commit, result } => model_selected(state, commit, result),
        Event::RunReverted {
            reverted,
            notices,
            context,
        } => {
            for notice in &notices {
                state
                    .transcript
                    .push(CellKind::Warning, &lines::inert(notice));
            }
            run_reverted(state, reverted, context)
        }
        Event::SessionTitle { epoch, title } => {
            if epoch == state.session_epoch
                && let Some(title) = title
                && state.session_title != title
            {
                state.session_title = title;
                return vec![Effect::Redraw];
            }
            Vec::new()
        }
        Event::AgentStopped { desc, result } => {
            let (kind, text) = match result {
                Err(err) if !err.contains("already ended") => (
                    CellKind::ResultDanger,
                    format!("[could not stop agent {desc}: {err}]"),
                ),
                _ => (CellKind::Warning, format!("[stopped agent {desc}]")),
            };
            state.transcript.push(kind, &text);
            vec![Effect::Redraw]
        }
        Event::CronDue(result) => {
            let due = result.ok().and_then(|due| due.into_iter().next());
            state.pending_cron.extend(due);
            if state.share.on {
                attach::wakeup_taken(state)
            } else {
                fire_next_wakeup(state)
            }
        }
        Event::SkillsBound(outcome) => skills::bound(state, outcome),
        Event::WakeupStopped(result) => goal::wakeup_stopped(state, result),
        Event::BackgroundKilled(result) => {
            let (kind, text) = match result {
                Ok(n) => (
                    CellKind::ResultWarn,
                    format!("[killed {n} background task(s)]"),
                ),
                Err(err) => (
                    CellKind::ResultDanger,
                    format!("[could not stop background tasks: {err}]"),
                ),
            };
            state.transcript.push(kind, &text);
            state.transcript.scroll_to_bottom();
            vec![Effect::Redraw]
        }
        Event::SessionCleared(answer) => commands::clear::answered(state, answer),
        Event::SessionRenamed {
            active_match,
            result,
        } => sessions::renamed(state, active_match, result),
        Event::FolderSwitched {
            folder_label,
            target,
            result,
        } => match result {
            Ok(switched) => {
                let switched = *switched;
                let notices = switched.info.notices.clone();
                state.forget_route();
                state.gateway_list = gateway_list::GatewayList::default();
                state.offers_refreshed_at = None;
                state.retired_notices_shown.clear();
                state.cron_poll = false;
                state.cron_checked = None;
                state.wakeup_stop_owed = false;
                state.wait_status = None;
                state.last_wait_seq = 0;
                state.model_error = None;
                state.live_cards.clear();
                state.run_draft = None;
                state.listing = None;
                state.metask_refused = false;
                state.help_dialog = None;
                state.search = None;
                state.info = switched.info;
                state.permission_places = switched.permission_places;
                state.session_rules = crate::kernel::PermissionRules::default();
                state.rules_dirty = false;
                state.pending_mode = None;
                state.pending_cron.clear();
                state.deferred_goal_after_run = None;
                state.queued_commit = None;
                state.pending_effort = None;
                state.stale_kernel_offer = None;
                state.mcp = mcp::Watch::default();
                state.teamwork = None;
                state.teamwork_board = None;
                state.viewer = None;
                state.skills_dialog = None;
                state.picker = None;
                state.skill_catalog = None;
                state.skills_unbound = None;
                state.skill_rows.clear();
                state.skill_count = None;
                state.additional_dirs = state.cli_additional_dirs.clone();
                state.start_model_source = switched.start_model_source;
                state.has_endpoint_override = switched.has_endpoint_override;
                state.user_switched_model = false;
                state.pending_retired_switch = None;
                state.offers_awaited = gateway_list::Awaited::Nothing;
                state.offers_wait_shown = false;
                state.offer_in_use = switched.offer_in_use;
                state.failure_route = switched.failure_route;
                if let Some(route) = switched.route {
                    state.route_provider = Some(route.provider_name);
                    state.route_endpoint = Some(route.endpoint);
                    state.credential_label = Some(route.origin.label().to_string());
                    state.metask_sign_in =
                        route.origin == crate::route::credentials::Origin::MetaskSignIn;
                    state.effort = route.effort.clone();
                    let key = model_picker::ModelKey::new(route.provider, route.model);
                    if let Some(effort) = &route.effort {
                        state.remembered_efforts.insert(key.clone(), effort.clone());
                    }
                    state.route_model = Some(key);
                } else {
                    state.route_provider = None;
                    state.route_endpoint = None;
                    state.credential_label = None;
                    state.metask_sign_in = false;
                    state.effort = None;
                    state.route_model = None;
                }
                if let Some(json) = switched.offers_json {
                    reports::adopt_offers(state, &json);
                }
                let mut fx = if state.start_model_source.is_some() {
                    startup_effects(state)
                } else {
                    Vec::new()
                };
                if let Some(bound) = switched.skills_bound {
                    fx.extend(skills::bound(state, bound));
                }
                if let Some(deferred) = switched.deferred_target {
                    let dropped = sessions::reset(state, deferred.untitled);
                    attach::reset_for_folder_switch(state, None);
                    for notice in notices {
                        state.transcript.push(CellKind::ResultWarn, &notice);
                    }
                    sessions::note_dropped(state, dropped);
                    fx.extend(attach::start_up(state, deferred));
                    return fx;
                }
                attach::reset_for_folder_switch(state, None);
                fx.extend(sessions::resumed(
                    state,
                    &target.line,
                    &switched.messages,
                    target.untitled,
                ));
                state.share.on_screen = Some(target.id.clone());
                for notice in notices {
                    state.transcript.push(CellKind::ResultWarn, &notice);
                }
                if let Some(json) = switched.goal_json {
                    state.goal_status = goal::decode(&json).map(|g| g.status);
                }
                if target.title.is_some() {
                    state.session_title = target.title;
                } else {
                    fx.push(Effect::Kernel(calls::Ask::SessionTitle {
                        epoch: state.session_epoch,
                        id: Some(target.id),
                    }));
                }
                fx
            }
            Err(err) => {
                if state.start.choosing() {
                    state.start = load_failure::Start::Settled;
                }
                state.transcript.push(
                    CellKind::ResultDanger,
                    &crate::l10n::resume_switch_failed(&folder_label, &err),
                );
                give_back_queued(state);
                state.transcript.scroll_to_bottom();
                vec![Effect::Redraw]
            }
        },
        Event::AllowRulePersisted(result) => {
            if let Ok(path) = result {
                state
                    .transcript
                    .push(CellKind::Notice, &format!("(persisted to {path})"));
                return vec![Effect::Redraw];
            }
            Vec::new()
        }
        Event::PermissionRulesUpdated(result) => {
            if result.is_ok() {
                state.rules_dirty = false;
            }
            Vec::new()
        }
        Event::PermissionModeSet { mode, result } => {
            match result {
                Ok(()) => {
                    state.info.permission_mode = mode;
                    state.pending_mode = None;
                }
                Err(err) if err.starts_with(BUSY) => {
                    state.pending_mode = (mode != state.info.permission_mode).then_some(mode);
                }
                Err(err) => {
                    state.pending_mode = None;
                    state
                        .transcript
                        .push(CellKind::ResultWarn, &crate::l10n::mode_not_changed(&err));
                    state.transcript.scroll_to_bottom();
                }
            }
            vec![Effect::Redraw]
        }
        Event::Feedback(done) => feedback::done(state, done),
        Event::TerminalSetupDone(result) => {
            let kitty = state.kitty;
            let succeeded = result.is_ok();
            let (kind, text) = match result {
                Ok(text) => (
                    CellKind::CommandResult,
                    crate::commands::terminal_setup::adapt(&text, kitty),
                ),
                Err(text) => (CellKind::ResultDanger, text),
            };
            let text = text.trim_end_matches('\n');
            let text = if text.is_empty() {
                "Terminal setup failed"
            } else {
                text
            };
            state.transcript.push(kind, text);
            state.transcript.scroll_to_bottom();
            if succeeded {
                vec![Effect::AskNewlineState, Effect::Redraw]
            } else {
                vec![Effect::Redraw]
            }
        }
        Event::NewlineState(answer) => {
            if let Some(newline) = answer {
                state.newline.handed = Some(newline);
            }
            vec![Effect::Redraw]
        }
        Event::ShellDone(result) => shell_ended(state, result),
        Event::TaskList(json) => {
            if let Ok(entries) = parse_task_list(&json) {
                set_tasks(state, entries);
            }
            vec![Effect::Redraw]
        }
    }
}

fn store_large(state: &mut UiState, text: &str) -> Option<String> {
    let root = state.state_root.as_ref()?;
    let stored = paste::is_large(text)
        .then(|| paste::store(root, text))
        .flatten()?;
    if let Some(id) = paste::placeholder_id(&stored) {
        state.session_pastes.push(id);
    }
    Some(stored)
}

fn panel_ticking(state: &UiState) -> bool {
    state.agents.iter().any(AgentJob::running) || state.tasks.iter().any(|t| t.done_at.is_some())
}

fn set_tasks(state: &mut UiState, entries: Vec<TaskEntry>) {
    let now = state.clock;
    let old = std::mem::take(&mut state.tasks);
    state.tasks = entries
        .into_iter()
        .map(|entry| {
            let done_at = (entry.status == "completed").then(|| {
                old.iter()
                    .find(|t| t.entry.id == entry.id)
                    .and_then(|t| t.done_at)
                    .unwrap_or(now)
            });
            TaskRow { entry, done_at }
        })
        .collect();
}

fn agent_event(state: &mut UiState, event: AgentLifecycle) {
    match event {
        AgentLifecycle::Spawned {
            id,
            agent_type,
            desc,
            ..
        } => {
            if !state.agents.iter().any(|a| a.id == id) {
                state.agents.push(AgentJob {
                    id,
                    agent_type,
                    desc,
                    state: "running".to_string(),
                    tool_calls: 0,
                    tokens: 0,
                    started: state.clock,
                    ended: None,
                });
            }
        }
        AgentLifecycle::Status {
            id,
            state: s,
            tool_calls,
            ..
        } => {
            let now = state.clock;
            if let Some(a) = state.agents.iter_mut().find(|a| a.id == id) {
                a.state = s;
                a.tool_calls = tool_calls;
                a.settle(now);
            }
        }
        AgentLifecycle::Done {
            id,
            state: s,
            tool_calls,
            tokens,
            ..
        } => {
            let now = state.clock;
            if let Some(a) = state.agents.iter_mut().find(|a| a.id == id) {
                a.state = s;
                a.tool_calls = tool_calls;
                a.tokens = tokens;
                a.settle(now);
            }
        }
    }
}

fn dispatch_kernel(state: &mut UiState, msg: KernelMsg) -> Vec<Effect> {
    match msg {
        KernelMsg::Event(event) => dispatch_core_event(state, event),
        KernelMsg::UiRequest(request) => {
            state.wait_status = None;
            state.collapse_thinking();
            let always = state.permission_places.always_comes_back();
            state.dialog = Some(Dialog::new(request, always).with_workspace(&state.info.cwd));
            state.gate = gate::Gate::new(state.answer_timing);
            state.gate.shown(state.clock);
            vec![Effect::Redraw]
        }
        KernelMsg::RunEnded(end) => run_ended(state, end),
        KernelMsg::Share(done) => attach::job_done(state, done),
        KernelMsg::TeamworkInterviewed(outcome) => {
            let mut fx = teamwork::interviewed(state, outcome);
            fx.insert(0, Effect::InterviewFinished);
            fx
        }
        KernelMsg::Compacted(outcome) => compaction_ended(state, outcome),
        KernelMsg::ShellDone(result) => shell_ended(state, result),
        KernelMsg::OffersRefreshed { ask, listed } => {
            if !state.offers_awaited.take_answer(ask) {
                return Vec::new();
            }
            offers_refreshed(state, listed)
        }
        KernelMsg::AllSessionsListed { seq, listed } => sessions::all_listed(state, seq, listed),
        KernelMsg::OpenRouterListed(result) => openrouter::listed(state, result),
        KernelMsg::McpWait(on) => {
            let Some(g) = state.generating_mut() else {
                return Vec::new();
            };
            if on {
                g.waiting = Some(MCP_WAIT_VERB);
            } else if g.waiting == Some(MCP_WAIT_VERB) {
                g.waiting = None;
            }
            vec![Effect::Redraw]
        }
        KernelMsg::LeanWait(on) => {
            let Some(g) = state.generating_mut() else {
                return Vec::new();
            };
            if on {
                g.waiting = Some(LEAN_WAIT_VERB);
            } else if g.waiting == Some(LEAN_WAIT_VERB) {
                g.waiting = None;
            }
            vec![Effect::Redraw]
        }
        KernelMsg::Warning(text) => {
            let shown = crate::l10n::unsaved_compaction_warning(&text).unwrap_or(text);
            let warning = Cell::new(CellKind::Warning, &lines::inert(&shown));
            attach::repeat_after_loading(state, &warning);
            state.transcript.push_cell(warning);
            vec![Effect::Redraw]
        }
        KernelMsg::Script(action) => match action {
            ScriptAction::Submit(text) => submit(state, text),
            ScriptAction::Notice(text) => {
                state.transcript.push(CellKind::Notice, &text);
                vec![Effect::Redraw]
            }
            ScriptAction::Stderr(text) => vec![Effect::WriteStderr(text), Effect::Redraw],
            ScriptAction::Panic => vec![Effect::Panic],
        },
    }
}

impl UiState {
    fn close_segment(&mut self) {
        if let Some(idx) = self.segment_cell.take() {
            self.transcript.update(idx, |cell| cell.open = false);
        }
    }

    fn push_tool_cell(&mut self, id: &str, name: &str, input: &str) -> usize {
        let mut cell = Cell::tool(id, name, input);
        cell.verbose = self.verbose;
        self.transcript.push_cell(cell)
    }

    fn feed_spinner(&mut self, name: &str) {
        if self.spinner_fed {
            return;
        }
        if let Some(g) = self.generating_mut() {
            g.current_tool = Some(name.to_string());
        }
        self.spinner_fed = true;
    }
}

fn dispatch_core_event(state: &mut UiState, event: CoreEvent) -> Vec<Effect> {
    match event {
        CoreEvent::TextChunk(text) => {
            state.wait_status = None;
            state.collapse_thinking();
            let idx = match state.segment_cell {
                Some(idx) => idx,
                None => {
                    let mut cell = Cell::new(CellKind::Assistant, "");
                    cell.open = true;
                    let idx = state.transcript.push_cell(cell);
                    state.segment_cell = Some(idx);
                    idx
                }
            };
            state.transcript.append_to(idx, &text);
        }
        CoreEvent::OutputSegmentBegin(_) => {
            state.close_segment();
            if let Some(idx) = state.continue_cell.take() {
                state.transcript.update(idx, |cell| cell.open = true);
                state.segment_cell = Some(idx);
            }
        }
        CoreEvent::OutputSegmentEnd(end) => {
            match end.disposition {
                Disposition::Continued => state.continue_cell = state.segment_cell,
                Disposition::Discarded => state.discarded_segment = false,
                _ => {}
            }
            state.close_segment();
        }
        CoreEvent::ThinkingChunk(text) => {
            state.wait_status = None;
            let clock = state.clock;
            if let Some(g) = state.generating_mut() {
                g.thinking
                    .get_or_insert_with(|| crate::app::Thinking {
                        text: String::new(),
                        started: clock,
                    })
                    .text
                    .push_str(&text);
            }
        }
        CoreEvent::ThinkingDiscarded(discarded) => {
            if let Some(thinking) = state.generating_mut().and_then(|g| g.thinking.as_mut()) {
                let keep = thinking.text.len().saturating_sub(discarded.bytes as usize);
                let mut cut = keep;
                while !thinking.text.is_char_boundary(cut) {
                    cut -= 1;
                }
                thinking.text.truncate(cut);
            }
        }
        CoreEvent::ToolStart(start) => {
            state.wait_status = None;
            state.collapse_thinking();
            state.close_segment();
            if let Some(g) = state.generating_mut() {
                g.tools.push((start.id.clone(), start.name.clone()));
            }
            let name = start.name.as_str();
            if tool_card::uses_dynamic_card(name) {
                state.live_cards.push(LiveCard {
                    id: start.id.clone(),
                    name: start.name.clone(),
                    input: start.input.clone(),
                    progress: None,
                });
                if tool_card::uses_live_card(name) {
                    state.feed_spinner(name);
                }
            } else if tool_card::show_start_card(name) {
                let idx = state.push_tool_cell(&start.id, name, &start.input);
                state.tool_cells.insert(start.id.clone(), idx);
                state.feed_spinner(name);
            }
        }
        CoreEvent::ToolProgress(progress) => {
            if let Some(card) = state.live_cards.iter_mut().find(|c| c.id == progress.id) {
                card.progress = Some(progress.text);
            }
        }
        CoreEvent::ToolResult(result) => {
            state.close_segment();
            if let Some(g) = state.generating_mut() {
                g.tools.retain(|(id, _)| *id != result.id);
            }
            let name = result.name.as_str();
            let outcome = ToolOutcome {
                content: result.content.clone(),
                is_error: result.is_error,
                elapsed_ms: result.elapsed_ms,
            };
            let live = tool_card::uses_live_card(name);
            if live || tool_card::has_progress_card(name) {
                state.live_cards.retain(|c| c.id != result.id);
            }
            if tool_card::has_progress_card(name) && !live {
                return vec![Effect::RedrawNow];
            }
            let idx = match state.tool_cells.get(&result.id) {
                Some(&idx) if !live || state.transcript.awaits_result(idx) => idx,
                _ => state.push_tool_cell(&result.id, name, &result.input),
            };
            state.transcript.update(idx, |cell| {
                if let Some(tool) = &mut cell.tool {
                    tool.outcome = Some(outcome);
                    tool.unanswered = false;
                }
            });
            return vec![Effect::RedrawNow];
        }
        CoreEvent::SetCurrentTool(tool) => {
            if let Some(g) = state.generating_mut() {
                g.current_tool = Some(tool.name);
            }
        }
        CoreEvent::AgentLifecycle(event) => agent_event(state, event),
        CoreEvent::TasksChanged(TasksChanged::Invalidated) => {
            return vec![Effect::RefreshTasks];
        }
        CoreEvent::TasksChanged(TasksChanged::Task { id, state: status }) => {
            match state.tasks.iter_mut().find(|t| t.entry.id == id) {
                Some(row) => {
                    if status == "completed" && row.done_at.is_none() {
                        row.done_at = Some(state.clock);
                    }
                    row.entry.status = status;
                }
                None => return vec![Effect::RefreshTasks],
            }
        }
        CoreEvent::ClearCurrentTool => {
            if let Some(g) = state.generating_mut() {
                g.current_tool = None;
            }
            state.spinner_fed = false;
        }
        CoreEvent::Usage(usage) => {
            state.context_tokens = usage.input_tokens
                + usage.cache_read_input_tokens
                + usage.cache_creation_input_tokens
                + usage.output_tokens;
            state.usage.add(&usage)
        }
        CoreEvent::ModelError(error) => {
            state.wait_status = None;
            state.model_error = Some(error);
        }
        CoreEvent::RetryNotice(r) => {
            state.discarded_segment = false;
            if r.retracted_visible_output {
                state
                    .transcript
                    .push(CellKind::Notice, crate::l10n::retry_cut_off_restarting());
            } else {
                return Vec::new();
            }
        }
        CoreEvent::WaitNotice(notice) => {
            if notice.seq != 0 && notice.seq < state.last_wait_seq {
                return Vec::new();
            }
            if notice.seq != 0 {
                state.last_wait_seq = notice.seq;
            }
            if notice.active {
                if !state.is_generating() || stopping::current(state).is_some() {
                    return Vec::new();
                }
                state.wait_status = Some(WaitStatus {
                    seq: notice.seq,
                    kind: notice.kind,
                    elapsed_ms: notice.elapsed_ms,
                    outage_elapsed_ms: notice.outage_elapsed_ms,
                    remaining_delay_ms: notice.remaining_delay_ms,
                    attempt: notice.attempt,
                    max: notice.max,
                    last_tick: state.clock,
                });
            } else {
                state.wait_status = None;
                if notice.leave_recovery_note {
                    let outage = format_short_duration(notice.outage_elapsed_ms);
                    state
                        .transcript
                        .push(CellKind::Notice, &crate::l10n::wait_recovered(&outage));
                }
            }
        }
        CoreEvent::RetryAttempt(_) => {
            return Vec::new();
        }
        CoreEvent::Notification(n) => {
            let shown = crate::l10n::notification(&n.message).unwrap_or_else(|| n.message.clone());
            state
                .transcript
                .push(CellKind::Warning, &lines::inert(&shown));
        }
        CoreEvent::RequestOverridesUnsent(unsent) => {
            if unsent.message.is_empty() {
                return Vec::new();
            }
            let shown = crate::l10n::unsent_overrides_notice(&unsent.message)
                .unwrap_or_else(|| unsent.message.clone());
            state
                .transcript
                .push(CellKind::Warning, &lines::inert(&shown));
        }
        CoreEvent::AutoCompact(c) => {
            let text = if c.cause.starts_with("context_window_exceeded") {
                crate::l10n::context_recovered(&c.cause, &c.dropped, &c.kept)
            } else {
                crate::l10n::context_auto_compacted(&c.dropped, &c.kept, &c.cause)
            };
            state.transcript.push(CellKind::Warning, &text);
        }
        CoreEvent::ContextWarning(w) => {
            state.context_tokens = w.current_tokens;
            state.transcript.push(
                CellKind::Warning,
                &crate::l10n::context_warning(
                    &w.current_tokens,
                    &w.warning_threshold,
                    &w.auto_compact_threshold,
                    &w.blocking_limit,
                ),
            );
        }
        CoreEvent::EnvironmentFault(f) => {
            let detail: String = f.detail.chars().take(400).collect();
            let tail = if f.count >= f.limit {
                crate::l10n::env_fault_stopping()
            } else {
                ""
            };
            state.transcript.push(
                CellKind::Warning,
                &crate::l10n::env_fault_line(&f.count, &f.limit, &f.tool, &f.code, &detail, &tail),
            );
        }
        CoreEvent::InputAdopted(adopted) => {
            let Some(pos) = state
                .queued
                .iter()
                .position(|q| q.input_id == Some(adopted.input_id))
            else {
                return Vec::new();
            };
            let q = state.queued.remove(pos);
            if !q.text.trim().is_empty() {
                state.collapse_thinking();
                state.close_segment();
                state.echo_user(&q.text);
                note_unregistered(state, &q.text);
            }
        }
        CoreEvent::StreamDone => {
            state.collapse_thinking();
        }
        CoreEvent::GoalUpdated(goal) => {
            state.goal_status = Some(goal.status);
            return Vec::new();
        }
        CoreEvent::SessionTitleUpdated(updated) => {
            state.session_title = sessions::tab_title(&updated.title);
            state.auto_title_pending = false;
            state.auto_title_armed_at = None;
            state.auto_title_polled_at = None;
            state.auto_title_ever_armed = true;
            return vec![Effect::Redraw];
        }
        CoreEvent::RunState(run) => {
            let graph =
                run.phase == "waiting" && run.waiting_for.as_deref() == Some("knowledge_graph");
            let Some(g) = state.generating_mut() else {
                return Vec::new();
            };
            if graph {
                g.waiting = Some(KG_WAIT_VERB);
            } else if g.waiting == Some(KG_WAIT_VERB) {
                g.waiting = None;
            } else {
                return Vec::new();
            }
        }
        CoreEvent::StreamBegin | CoreEvent::Other(_) => {
            return Vec::new();
        }
    }
    vec![Effect::Redraw]
}

pub const API_ERROR_NEXT: &str =
    "Retry with /retry, or switch models or compact the context first.";

fn api_error_headline(category: &str) -> &'static str {
    match category {
        "authentication" => crate::l10n::api_error_authentication(),
        "permission" => crate::l10n::api_error_permission(),
        "payment_required" => crate::l10n::api_error_payment_required(),
        "not_found" => crate::l10n::api_error_not_found(),
        "invalid_request" => crate::l10n::api_error_invalid_request(),
        "context_window" => crate::l10n::api_error_context_window(),
        "rate_limited" => crate::l10n::api_error_rate_limited(),
        "overloaded" => crate::l10n::api_error_overloaded(),
        "server_error" => crate::l10n::api_error_server_error(),
        "timeout" => crate::l10n::api_error_timeout(),
        "connection" => crate::l10n::api_error_connection(),
        "stream_interrupted" => crate::l10n::api_error_stream_interrupted(),
        "output_limit" => crate::l10n::api_error_output_limit(),
        _ => crate::l10n::api_error_unknown(),
    }
}

fn api_error_next(state: &UiState) -> String {
    let fallback = || crate::l10n::api_error_next().to_string();
    let (Some(error), Some(route)) = (&state.model_error, &state.failure_route) else {
        return fallback();
    };
    let env_path = state
        .state_root
        .as_ref()
        .map(|root| {
            crate::route::credentials::dotenv::path_in(root)
                .display()
                .to_string()
        })
        .unwrap_or_default();
    next_step::render(
        &error.category,
        error.code.as_deref(),
        route,
        &env_path,
        error.retry_after_ms,
    )
    .unwrap_or_else(fallback)
}

fn stop_notice(state: &UiState, end: &RunEnd) -> Option<(CellKind, String)> {
    let stop = match end.stop {
        Some(stop) => stop,
        None => {
            return match end.outcome {
                RunOutcome::Failed => {
                    let raw = end.error.clone().unwrap_or_else(|| "RunFailed".to_string());
                    let shown = crate::l10n::run_error(&raw).unwrap_or(raw);
                    Some((CellKind::Error, crate::l10n::stop_error(&shown)))
                }
                RunOutcome::Aborted => Some((
                    CellKind::Notice,
                    crate::l10n::stop_interrupted().to_string(),
                )),
                RunOutcome::Completed => None,
            };
        }
    };
    match stop {
        StopReason::EndTurn | StopReason::Backgrounded => None,
        StopReason::Aborted => Some((
            CellKind::Notice,
            crate::l10n::stop_interrupted().to_string(),
        )),
        StopReason::MaxTurns => Some((
            CellKind::Warning,
            crate::l10n::stop_max_turns(&end.turns, &end.tool_calls),
        )),
        StopReason::ToolLoop => {
            Some((CellKind::Warning, crate::l10n::stop_tool_loop().to_string()))
        }
        StopReason::ApiError => {
            if let Some(left_out) = oversize::left_out(state) {
                let message = state
                    .model_error
                    .as_ref()
                    .map(|e| e.message.as_str())
                    .unwrap_or_default();
                return Some((CellKind::Error, left_out.notice(message)));
            }
            if let Some(notice) = state.model_error.as_ref().and_then(bad_network_stop_notice) {
                return Some((CellKind::Error, notice));
            }
            let next = api_error_next(state);
            Some((
                CellKind::Error,
                match state.model_error.as_ref().filter(|e| !e.message.is_empty()) {
                    Some(e) => {
                        let headline = if crate::l10n::current() == crate::l10n::Lang::ZhCn {
                            api_error_headline(&e.category)
                        } else {
                            crate::l10n::api_error_unknown()
                        };
                        format!(
                            "{headline}\n{}\n{next}",
                            crate::l10n::api_error_origin(&e.message)
                        )
                    }
                    None => format!("{}\n{next}", crate::l10n::api_error_fallback()),
                },
            ))
        }
        StopReason::ToolError => {
            Some((CellKind::Error, crate::l10n::stop_tool_error().to_string()))
        }
        StopReason::Budget => Some((
            CellKind::Warning,
            crate::l10n::stop_budget(&budget_tokens(&state.usage)),
        )),
        StopReason::CheckpointResourceLimit => Some((
            CellKind::Error,
            "Stopped: the session exceeded its checkpoint size limit. Run /compact or start a new session.".to_string(),
        )),
        StopReason::CheckpointBudgetExhausted => Some((
            CellKind::Error,
            "Stopped: the session exceeded its checkpoint budget. Run /compact or start a new session.".to_string(),
        )),
    }
}

fn budget_tokens(usage: &Usage) -> String {
    if usage.cache_read_input_tokens == 0 && usage.cache_creation_input_tokens == 0 {
        return format!(
            "{} input and {} output",
            usage.input_tokens, usage.output_tokens
        );
    }
    format!(
        "{} input, {} output, {} cache-read and {} cache-write",
        usage.input_tokens,
        usage.output_tokens,
        usage.cache_read_input_tokens,
        usage.cache_creation_input_tokens
    )
}

pub const TOOL_LOOP_STOPPED: &str = "Stopped: the last tool rounds kept failing or brought back nothing new (see above).\nChange direction or give it a new lead, then type your next step.";

pub const INTERRUPTED: &str = "  ⎿  Interrupted · What should metacodes do instead?";

fn takes_wakeups(state: &UiState) -> bool {
    may_take_wakeups(state) && !attach::box_opened(state)
}

fn may_take_wakeups(state: &UiState) -> bool {
    !state.is_generating()
        && state.start == load_failure::Start::Settled
        && state.share.accepts_work()
        && !state.share.wakeups_rest(state.clock)
        && !state.awaiting_post_switch_effort()
        && state.dialog.is_none()
        && state.info.unbound.is_none()
        && state.queued.is_empty()
}

fn fire_next_wakeup(state: &mut UiState) -> Vec<Effect> {
    if state.wakeup_stop_owed || !takes_wakeups(state) {
        return Vec::new();
    }
    match state.pending_cron.pop_front() {
        Some(prompt) => fire_cron(state, prompt),
        None => Vec::new(),
    }
}

fn fire_cron(state: &mut UiState, prompt: String) -> Vec<Effect> {
    state.share.wakeup_fired();
    state
        .transcript
        .push(CellKind::Notice, &format!("[cron fired] {prompt}"));
    state.transcript.scroll_to_bottom();
    state.start_generating();
    vec![Effect::RunMacro(prompt), Effect::RedrawNow]
}

fn run_ended(state: &mut UiState, end: RunEnd) -> Vec<Effect> {
    if state.switcher.view != agents::AgentView::Closed {
        state.switcher.close();
    }
    state.help_open = false;
    state.collapse_thinking();
    state.close_segment();
    state.continue_cell = None;
    state.discarded_segment = false;
    state.wait_status = None;
    state.last_wait_seq = 0;
    state.dialog = None;
    state.live_cards.clear();
    state.spinner_fed = false;
    if let Some((kind, text)) = stop_notice(state, &end) {
        state.transcript.push(kind, &text);
    }
    metask::note_run_end(state, end.stop);
    let draft = state.run_draft.take();
    let left_out = (end.stop == Some(StopReason::ApiError))
        .then(|| oversize::left_out(state))
        .flatten();
    if left_out.is_some()
        && let Some(draft) = draft
    {
        oversize::put_back(state, &draft);
    }
    let reported = if end.stop == Some(StopReason::ApiError) && left_out.is_none() {
        feedback::after_model_error(state)
    } else {
        Vec::new()
    };
    state.model_error = None;
    state.phase = Phase::Input;
    state.share.wakeup_ended(state.clock);
    let end_turn = end.stop == Some(StopReason::EndTurn)
        || (end.stop.is_none() && end.outcome == RunOutcome::Completed);
    if end_turn && !state.auto_title_ever_armed {
        state.auto_title_ever_armed = true;
        state.auto_title_pending = true;
        state.auto_title_armed_at = Some(state.clock);
        state.auto_title_polled_at = None;
    }
    let mut fx = vec![Effect::RunFinished, Effect::RedrawNow];
    fx.extend(attach::content_changed(state));
    if state.session_title.is_none() {
        fx.push(Effect::Kernel(calls::Ask::SessionTitle {
            epoch: state.session_epoch,
            id: None,
        }));
    }
    fx.extend(reported);
    fx.extend(deferred_until_idle(state));
    state.deferred_goal_after_run = None;
    if end.outcome == RunOutcome::Failed {
        fx.extend(goal::stop_loop_after_failure(state, None));
    }
    let aborted = end.outcome == RunOutcome::Aborted;
    if aborted {
        cancel_held_commands(state);
    }
    if state.awaiting_post_switch_effort() {
        if aborted {
            if state.queued.is_empty() {
                fx.extend(goal::after_run(state, true));
            } else {
                state.loop_remaining = None;
            }
        } else if state.queued.is_empty() {
            state.deferred_goal_after_run = Some(false);
        } else {
            state.loop_remaining = None;
        }
    } else {
        if state.queued.is_empty() {
            fx.extend(goal::after_run(state, aborted));
        } else {
            state.loop_remaining = None;
        }
        fx.extend(submit_next_queued(state));
    }
    fx
}

fn deferred_until_idle(state: &mut UiState) -> Vec<Effect> {
    let mut fx = Vec::new();
    if let Some(commit) = state.queued_commit.take() {
        state.queued_switch_pending = true;
        state.pending_retired_switch = None;
        fx.push(Effect::SelectOffer(commit));
        if let Some(pending) = state.pending_effort.take() {
            state.pending_effort = Some(PendingEffort::AfterSwitch(pending.into_raw()));
        }
    } else {
        state.queued_switch_pending = false;
        if retired_model::login_dialog_open(state) {
            state.pending_retired_switch = None;
        } else if !state.user_switched_model
            && let Some(pending) = state.pending_retired_switch.take()
            && retired_model::session_uses(state, &pending.old_model)
        {
            fx.push(retired_model::dispatch_rebind(pending));
        }
    }
    let skill_changes = std::mem::take(&mut state.pending_skill_changes);
    if !skill_changes.is_empty() {
        fx.push(reports::save_skill_changes(state, &skill_changes));
    }
    if state.rules_dirty {
        fx.push(Effect::UpdatePermissionRules {
            places: state.permission_places.clone(),
            session: state.session_rules.clone(),
        });
    }
    if let Some(mode) = state.pending_mode.take() {
        fx.push(Effect::SetPermissionMode(mode));
    }
    if state.wakeup_stop_owed {
        fx.push(Effect::StopWakeup);
    }
    fx
}

fn compaction_ended(
    state: &mut UiState,
    outcome: Result<crate::kernel::CompactReport, String>,
) -> Vec<Effect> {
    let mut fx = vec![Effect::CompactFinished, Effect::RedrawNow];
    fx.extend(attach::content_changed(state));
    if state.is_compacting() {
        state.wait_status = None;
        state.last_wait_seq = 0;
        state.phase = Phase::Input;
    }
    let aborted = matches!(
        &outcome,
        Ok(report) if report.outcome == crate::kernel::CompactOutcome::Aborted
    );
    fx.extend(calls::reply(
        state,
        calls::Ask::Compact,
        outcome.map(crate::kernel::Reply::Compact),
    ));
    if state.is_generating() {
        return fx;
    }
    fx.extend(deferred_until_idle(state));
    if aborted {
        cancel_held_commands(state);
    }
    if let Some(applied) = apply_queued_effort(state) {
        fx.extend(applied);
    } else if takes_queued(state) {
        fx.extend(submit_next_queued(state));
    }
    fx
}

fn shell_ended(state: &mut UiState, result: Result<String, String>) -> Vec<Effect> {
    let mut fx = vec![Effect::ShellFinished, Effect::RedrawNow];
    fx.extend(attach::content_changed(state));
    if state.is_running_shell() {
        state.phase = Phase::Input;
    }
    let interrupted = result.as_ref().is_ok_and(|json| shell_interrupted(json));
    match result {
        Ok(json) => state.push_result(&shell_output_text(&json)),
        Err(err) => {
            state
                .transcript
                .push(CellKind::Error, &format!("! error: {err}"));
        }
    }
    state.transcript.scroll_to_bottom();
    if state.is_generating() {
        return fx;
    }
    fx.extend(deferred_until_idle(state));
    if interrupted {
        cancel_held_commands(state);
    }
    if let Some(applied) = apply_queued_effort(state) {
        fx.extend(applied);
    }
    fx
}

fn finish_post_switch_turn(state: &mut UiState) -> Vec<Effect> {
    let deferred_goal = state.deferred_goal_after_run.take();
    if takes_queued(state) {
        state.loop_remaining = None;
        return submit_next_queued(state);
    }
    if let Some(aborted) = deferred_goal
        && state.queued.is_empty()
        && !state.is_generating()
    {
        return goal::after_run(state, aborted);
    }
    Vec::new()
}

fn run_reverted(
    state: &mut UiState,
    reverted: Option<String>,
    context: Option<calls::ContextReading>,
) -> Vec<Effect> {
    let mut fx = match reverted {
        Some(json) if !json.is_empty() => {
            let reload = reports::adopt_route(state, &json);
            if let Some(PendingEffort::Queued(raw)) = state
                .pending_effort
                .take_if(|p| matches!(p, PendingEffort::Queued(_)))
            {
                state.pending_effort = Some(PendingEffort::AfterSwitchOffers(raw));
            }
            vec![reload, Effect::Redraw]
        }
        _ => {
            let mut fx = Vec::new();
            if let Some(applied) = apply_queued_effort(state) {
                fx.extend(applied);
            } else if !state.queued_switch_pending
                && !state.is_generating()
                && state.effort.is_none()
                && let Some(offer_id) = state.stale_kernel_offer.clone()
            {
                fx.push(reports::reconcile_effort_clear_request(offer_id, None));
            }
            fx
        }
    };
    if let Some(reading) = context
        && state.adopt_context(reading)
        && !fx.contains(&Effect::Redraw)
    {
        fx.push(Effect::Redraw);
    }
    fx
}

fn apply_queued_effort(state: &mut UiState) -> Option<Vec<Effect>> {
    let Some(PendingEffort::Queued(raw)) = state
        .pending_effort
        .take_if(|p| matches!(p, PendingEffort::Queued(_)))
    else {
        return None;
    };
    let mut fx = commands::effort::apply(state, &raw, true);
    let sent_effort = fx.iter().any(|effect| {
        matches!(
            effect,
            Effect::Kernel(calls::Ask::Slot {
                slot: crate::kernel::Slot::SetReasoningEffort,
                ..
            })
        )
    });
    if !state.queued_switch_pending
        && !sent_effort
        && state.effort.is_none()
        && let Some(offer_id) = state.stale_kernel_offer.clone()
    {
        fx.push(reports::reconcile_effort_clear_request(offer_id, None));
    }
    fx.extend(finish_post_switch_turn(state));
    Some(fx)
}

pub const HELD_COMMAND_NOTE: &str =
    "will run when this reply finishes · Esc interrupts the reply and cancels it";

const HELD_COMMAND_SHOWN: usize = 60;

fn command_label(text: &str) -> String {
    let line = commands::trim_line(text).lines().next().unwrap_or("");
    let head = crate::text::truncate_to_width(line, HELD_COMMAND_SHOWN);
    if head.len() == line.len() {
        return line.to_string();
    }
    format!("{head}…")
}

pub fn during_reply(state: &UiState, line: &str) -> Option<DuringReply> {
    commands::during_reply(line, |name| skills::invocable(state, name))
}

fn hold_command(state: &mut UiState, text: String) -> Vec<Effect> {
    let local = state.next_local;
    state.next_local += 1;
    let note = format!(
        "{} {}",
        command_label(&text),
        crate::l10n::hint_held_command()
    );
    state.push_history(&text);
    state.paste_hint = false;
    state.queued.push(Queued {
        local,
        text,
        sent: false,
        input_id: None,
    });
    state.transcript.push(CellKind::Notice, &note);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

pub const AUTO_TITLE_POLL_INTERVAL: Duration = Duration::from_millis(300);
pub const AUTO_TITLE_POLL_WINDOW: Duration = Duration::from_secs(7);

pub fn hold_confirmed_resume(
    state: &mut UiState,
    resume: crate::kernel::OpenTarget,
) -> Vec<Effect> {
    let local = state.next_local;
    state.next_local += 1;
    let note = format!(
        "{} {}",
        command_label(&resume.line),
        crate::l10n::hint_held_command()
    );
    state.queued.push(Queued {
        local,
        text: resume.line.clone(),
        sent: false,
        input_id: None,
    });
    state.pending_resume = Some((local, resume));
    state.pending_folder_switch = None;
    state.transcript.push(CellKind::Notice, &note);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

pub fn hold_confirmed_folder_switch(
    state: &mut UiState,
    folder: String,
    folder_label: String,
    target: crate::kernel::OpenTarget,
) -> Vec<Effect> {
    let local = state.next_local;
    state.next_local += 1;
    let note = format!(
        "{} {}",
        command_label(&target.line),
        crate::l10n::hint_held_command()
    );
    state.queued.push(Queued {
        local,
        text: target.line.clone(),
        sent: false,
        input_id: None,
    });
    state.pending_resume = None;
    state.pending_folder_switch = Some((local, folder, folder_label, target));
    state.transcript.push(CellKind::Notice, &note);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn cancel_held_commands(state: &mut UiState) {
    let queued = std::mem::take(&mut state.queued);
    let (held, kept): (Vec<Queued>, Vec<Queued>) = queued
        .into_iter()
        .partition(|q| during_reply(state, &q.text).is_some());
    state.queued = kept;
    if let Some((local, _)) = &state.pending_resume
        && held.iter().any(|q| q.local == *local)
    {
        state.pending_resume = None;
    }
    if let Some((local, _, _, _)) = &state.pending_folder_switch
        && held.iter().any(|q| q.local == *local)
    {
        state.pending_folder_switch = None;
    }
    for q in held {
        state
            .transcript
            .push(CellKind::Notice, &cancelled_note(&q.text));
    }
}

pub fn cancelled_note(text: &str) -> String {
    crate::l10n::stop_cancelled_command(&command_label(text))
}

pub fn give_back_queued(state: &mut UiState) {
    let queued = std::mem::take(&mut state.queued);
    if !queued.is_empty() {
        state.pending_resume = None;
        state.pending_folder_switch = None;
        give_back(state, queued);
    }
}

pub fn give_back(state: &mut UiState, queued: Vec<Queued>) {
    let (commands, messages): (Vec<Queued>, Vec<Queued>) = queued
        .into_iter()
        .partition(|q| runs_alone(state, &q.text) || q.text.trim_start().starts_with('!'));
    sessions::note_dropped(state, commands);
    if messages.is_empty() {
        return;
    }
    let text = messages
        .into_iter()
        .map(|q| q.text)
        .collect::<Vec<_>>()
        .join("\n\n");
    state
        .transcript
        .push(CellKind::Notice, load_failure::BACK_IN_THE_PROMPT);
    let lost = paste::lost(state.state_root.as_deref(), &text, &state.session_pastes);
    if lost > 0 {
        state
            .transcript
            .push(CellKind::ResultWarn, &load_failure::lost_pastes(lost));
    }
    attach::put_before_draft(state, text);
}

fn runs_alone(state: &UiState, text: &str) -> bool {
    shell_command(text).is_some() || during_reply(state, text).is_some()
}

fn takes_queued(state: &UiState) -> bool {
    !state.queued.is_empty() && attach::surface_clear(state)
}

fn submit_next_queued(state: &mut UiState) -> Vec<Effect> {
    let Some(first_local) = state.queued.first().map(|q| q.local) else {
        return Vec::new();
    };
    if state
        .pending_resume
        .as_ref()
        .is_some_and(|(local, _)| *local == first_local)
    {
        state.queued.remove(0);
        if let Some((_, resume)) = state.pending_resume.take() {
            return sessions::resume(state, resume);
        }
    }
    if state
        .pending_folder_switch
        .as_ref()
        .is_some_and(|(local, _, _, _)| *local == first_local)
    {
        state.queued.remove(0);
        if let Some((_, folder, folder_label, target)) = state.pending_folder_switch.take() {
            return vec![
                Effect::SwitchFolder {
                    folder,
                    folder_label,
                    target,
                },
                Effect::Redraw,
            ];
        }
    }
    let Some(first) = state.queued.first() else {
        return Vec::new();
    };
    let count = if runs_alone(state, &first.text) {
        1
    } else {
        state
            .queued
            .iter()
            .take_while(|q| !runs_alone(state, &q.text))
            .count()
    };
    let parts = state.queued.drain(..count).map(|q| q.text).collect();
    submit_parts_recorded(state, parts, false)
}

pub const MAX_REPLAYED_MESSAGES: usize = 200;
pub const CONTINUE_AFTER_TRUNCATION: &str = "Your previous response was cut off by the token limit. Continue exactly where you left off, without repeating.";

fn has_block(m: &SavedMessage, kind: &str) -> bool {
    m.blocks.iter().any(|b| b.kind == kind)
}

pub(crate) fn is_prompt(m: &SavedMessage) -> bool {
    m.role == "user"
        && m.origin == "participant"
        && !has_block(m, "tool_result")
        && (has_block(m, "text") || has_block(m, "image"))
}

fn replay_window_start(messages: &[SavedMessage]) -> usize {
    if messages.len() <= MAX_REPLAYED_MESSAGES {
        return 0;
    }
    let earliest = messages.len() - MAX_REPLAYED_MESSAGES;
    let tail = &messages[earliest..];
    tail.iter()
        .position(is_prompt)
        .or_else(|| tail.iter().position(|m| m.role == "assistant"))
        .map(|i| earliest + i)
        .unwrap_or(messages.len())
}

pub const HOST_CONTEXT_HEAD: &str =
    "<system-reminder>\nThe host application provided the following context for this request:\n";
pub const HOST_CONTEXT_TAIL: &str = "</system-reminder>";

pub fn strip_host_context(text: &str) -> &str {
    if !text.starts_with(HOST_CONTEXT_HEAD) {
        return text;
    }
    match text.find(HOST_CONTEXT_TAIL) {
        Some(end) => {
            let rest = &text[end + HOST_CONTEXT_TAIL.len()..];
            rest.strip_prefix('\n').unwrap_or(rest)
        }
        None => text,
    }
}

const SHELL_RECORD_PREFIX: &str = "[shell] $ ";

fn shell_record(text: &str) -> Option<(&str, &str)> {
    let (command, result) = text.strip_prefix(SHELL_RECORD_PREFIX)?.split_once('\n')?;
    let value: serde_json::Value = serde_json::from_str(result).ok()?;
    let fields = value.as_object()?;
    let text_field = |name: &str| fields.get(name).is_some_and(serde_json::Value::is_string);
    let flag = |name: &str| fields.get(name) == Some(&serde_json::Value::Bool(true));
    (text_field("stdout")
        || text_field("stderr")
        || fields
            .get("exit_code")
            .is_some_and(serde_json::Value::is_i64)
        || flag("interrupted")
        || flag("auto_backgrounded"))
    .then_some((command, result))
}

pub fn resumed_summary(messages: usize) -> String {
    format!("Resumed session ({messages} messages). Continue by sending a message.")
}

pub fn replay(state: &mut UiState, messages: &[SavedMessage]) {
    let seed_history = state.history.is_empty();
    let start = replay_window_start(messages);
    if start > 0 {
        state.transcript.push(
            CellKind::Notice,
            &format!("… {start} earlier messages · /transcript shows the whole conversation"),
        );
    }
    replay_from(state, messages, start, seed_history);
    state.live_cards.clear();
    state.spinner_fed = false;
    state.transcript.scroll_to_bottom();
}

pub fn replay_after(state: &mut UiState, messages: &[SavedMessage], shown: usize) {
    let anchor = state.transcript.anchor();
    replay_from(state, messages, shown, false);
    state.live_cards.clear();
    state.spinner_fed = false;
    match anchor {
        Some(anchor) => state.transcript.hold_at(anchor),
        None => state.transcript.scroll_to_bottom(),
    }
}

fn mark_missing_results(state: &mut UiState, messages: &[SavedMessage], start: usize) {
    let answered: std::collections::HashSet<&str> = messages
        .iter()
        .flat_map(|m| m.blocks.iter())
        .filter(|b| b.kind == "tool_result")
        .map(|b| b.tool_use_id.as_str())
        .collect();
    let missing = messages[start..]
        .iter()
        .flat_map(|m| m.blocks.iter())
        .filter(|b| b.kind == "tool_use" && !answered.contains(b.id.as_str()));
    for b in missing {
        let idx = match state.tool_cells.get(&b.id) {
            Some(&idx) => idx,
            None if tool_card::show_start_card(&b.name) => {
                let idx = state.push_tool_cell(&b.id, &b.name, &b.input);
                state.tool_cells.insert(b.id.clone(), idx);
                idx
            }
            None => continue,
        };
        state.transcript.update(idx, |cell| {
            if let Some(tool) = &mut cell.tool {
                tool.unanswered = tool.outcome.is_none();
            }
        });
    }
}

fn replay_from(state: &mut UiState, messages: &[SavedMessage], start: usize, seed_history: bool) {
    let calls: HashMap<&str, (&str, &str)> = messages
        .iter()
        .flat_map(|m| m.blocks.iter())
        .filter(|b| b.kind == "tool_use")
        .map(|b| (b.id.as_str(), (b.name.as_str(), b.input.as_str())))
        .collect();
    for m in &messages[start..] {
        let continuation = m.blocks.len() == 1
            && m.blocks[0].kind == "text"
            && m.blocks[0].text == CONTINUE_AFTER_TRUNCATION;
        if continuation || m.origin == "host" {
            continue;
        }
        if m.role == "assistant" {
            let mut text: Vec<&str> = Vec::new();
            let mut thought = false;
            for b in &m.blocks {
                match b.kind.as_str() {
                    "text" => {
                        text.push(b.text.as_str());
                        thought = false;
                    }
                    "thinking" if !thought => {
                        if !text.is_empty() {
                            state.transcript.push(CellKind::Assistant, &text.join("\n"));
                            text.clear();
                        }
                        state
                            .transcript
                            .push(CellKind::Thinking, crate::l10n::thinking_thought());
                        thought = true;
                    }
                    _ => {}
                }
            }
            if !text.is_empty() {
                state.transcript.push(CellKind::Assistant, &text.join("\n"));
            }
            for b in m.blocks.iter().filter(|b| b.kind == "tool_use") {
                dispatch_core_event(
                    state,
                    CoreEvent::ToolStart(ToolStart {
                        id: b.id.clone(),
                        name: b.name.clone(),
                        input: b.input.clone(),
                    }),
                );
            }
            continue;
        }
        if has_block(m, "tool_result") {
            for b in m.blocks.iter().filter(|b| b.kind == "tool_result") {
                let (name, input) = calls
                    .get(b.tool_use_id.as_str())
                    .copied()
                    .unwrap_or(("", "{}"));
                dispatch_core_event(
                    state,
                    CoreEvent::ToolResult(ToolResult {
                        id: b.tool_use_id.clone(),
                        name: name.to_string(),
                        input: input.to_string(),
                        content: b.content.clone(),
                        is_error: b.is_error,
                        elapsed_ms: 0,
                    }),
                );
            }
            continue;
        }
        if m.blocks.len() == 1 && m.blocks[0].kind == "text" && m.blocks[0].host_injected {
            continue;
        }
        if let [only] = m.blocks.as_slice()
            && only.kind == "text"
            && let Some((command, result)) = shell_record(&only.text)
        {
            let mut echo = String::from("!");
            crate::transcript::tool_card::append_printable(&mut echo, command);
            state.echo_user(&echo);
            if seed_history {
                state.push_history(&echo);
            }
            state.push_result(&shell_output_text(result));
            continue;
        }
        let mut text = String::new();
        let mut has_text = false;
        for b in m.blocks.iter().filter(|b| !b.host_injected) {
            match b.kind.as_str() {
                "text" => {
                    if !text.is_empty() {
                        text.push('\n');
                    }
                    let body = strip_host_context(&b.text);
                    text.push_str(crate::commands::macros::command_for(body).unwrap_or(body));
                    has_text = true;
                }
                "image" => {
                    if !text.is_empty() {
                        text.push(' ');
                    }
                    text.push_str("[image]");
                }
                _ => {}
            }
        }
        if !text.is_empty() {
            state.echo_user(&text);
            if seed_history && has_text {
                state.push_history(&text);
            }
        }
    }
    mark_missing_results(state, messages, start);
}

const FORGET_DELAY: std::time::Duration = std::time::Duration::from_secs(1);

fn submits_forget_row(state: &mut UiState, key: &KeyEvent) -> bool {
    let submit_key = match key.code {
        KeyCode::Enter => !key
            .modifiers
            .intersects(KeyModifiers::SHIFT | KeyModifiers::ALT | KeyModifiers::CONTROL),
        KeyCode::Char('m') => key.modifiers == KeyModifiers::CONTROL,
        _ => false,
    };
    if !submit_key {
        return false;
    }
    let text = state.composer.text().to_string();
    forget_blocked(state, &text)
}

fn forget_blocked(state: &mut UiState, text: &str) -> bool {
    let forget = state
        .slash_rows
        .iter()
        .any(|row| row.arg_of == login::FORGET_PARENT && row.name == text);
    if !forget {
        return false;
    }
    if state.key_repeat {
        return true;
    }
    let Some((filled_at, armed)) = state.forget_fill.clone() else {
        return false;
    };
    if armed != text {
        return false;
    }
    let now = state.clock;
    if now.saturating_duration_since(filled_at) < FORGET_DELAY {
        state.forget_fill = Some((now, armed));
        return true;
    }
    state.forget_fill = None;
    false
}

pub fn submit(state: &mut UiState, text: String) -> Vec<Effect> {
    submit_parts(state, vec![text])
}

fn submit_parts(state: &mut UiState, parts: Vec<String>) -> Vec<Effect> {
    submit_parts_recorded(state, parts, true)
}

fn submit_parts_recorded(
    state: &mut UiState,
    parts: Vec<String>,
    record_history: bool,
) -> Vec<Effect> {
    let text = parts.join("\n\n");
    if let Some(fx) = attach::submit(state, &text) {
        return fx;
    }
    if forget_blocked(state, &text) {
        state.set_draft(&text);
        return vec![Effect::Redraw];
    }
    let mut answered = Vec::new();
    if feedback::active(state) && !state.is_generating() {
        match feedback::answer(state, &text) {
            feedback::Answered::Taken(fx) => return fx,
            feedback::Answered::PassOn(fx) => answered = fx,
        }
    }
    answered.extend(submit_input(state, text, &parts, record_history));
    answered
}

fn steer_next_queued(state: &mut UiState) -> Option<Vec<Effect>> {
    let pos = state.queued.iter().position(|q| !q.sent)?;
    if !state.is_steerable(&state.queued[pos].text) {
        return None;
    }
    let local = state.queued[pos].local;
    let expanded = paste::expand(
        state.state_root.as_deref(),
        &state.queued[pos].text,
        &state.session_pastes,
    );
    state.queued[pos].sent = true;
    if state.info.unbound.is_none()
        && let Some(url) = state.route_endpoint.clone()
    {
        proxy_notice::note_outbound_url(state, &url);
    }
    Some(vec![
        Effect::SubmitInput {
            local,
            text: expanded,
        },
        Effect::Redraw,
    ])
}

fn submit_input(
    state: &mut UiState,
    text: String,
    parts: &[String],
    record_history: bool,
) -> Vec<Effect> {
    if commands::asks_to_exit(&text)
        && (stopping::exit_held(state) || stopping::current(state).is_some())
    {
        return stopping::exit_asked(state, stopping::ExitKey::Command);
    }
    if stopping::current(state).is_some() {
        state.set_draft(&text);
        return vec![Effect::Redraw];
    }
    if state.is_generating() {
        let class = during_reply(state, &text);
        if class.is_some() {
            state.close_segment();
        }
        match class {
            Some(DuringReply::Now | DuringReply::NextTurn) => {
                if record_history {
                    state.push_history(&text);
                }
                state.paste_hint = false;
                return commands::dispatch(state, &text).unwrap_or_else(|| vec![Effect::Redraw]);
            }
            Some(DuringReply::AfterReply) => return hold_command(state, text),
            None => {}
        }
        if record_history {
            state.push_history(&text);
        }
        state.paste_hint = false;
        let local = state.next_local;
        state.next_local += 1;
        state.queued.push(Queued {
            local,
            text,
            sent: false,
            input_id: None,
        });
        return vec![Effect::Redraw];
    }
    if record_history {
        state.push_history(&text);
    }
    state.paste_hint = false;
    let expanded = paste::expand(state.state_root.as_deref(), &text, &state.session_pastes);
    if let Some(command) = shell_command(&expanded) {
        let mut echo = String::new();
        crate::transcript::tool_card::append_printable(&mut echo, &text);
        state.echo_user(&echo);
        state.start_shell();
        return vec![Effect::RunShell(command), Effect::RedrawNow];
    }
    if let Some(fx) = skills::dispatch(state, &text) {
        return fx;
    }
    if let Some(fx) = commands::dispatch(state, &text) {
        return fx;
    }
    if teamwork::drafting(state) {
        if state.composer.text().is_empty() {
            state.composer.set_text(&text);
        }
        state
            .transcript
            .push(CellKind::ResultWarn, teamwork::STILL_INTERVIEWING);
        state.transcript.scroll_to_bottom();
        return vec![Effect::Redraw];
    }
    if let Some(fx) = refuse_unbound(state, &text) {
        return fx;
    }
    state.echo_user(&text);
    let draft = text.clone();
    for part in parts {
        note_unregistered(state, part);
    }
    state.agents.retain(AgentJob::running);
    let viewed_gone = state
        .switcher
        .viewing_id
        .as_ref()
        .is_some_and(|id| !state.agents.iter().any(|a| &a.id == id));
    if state.switcher.sel > state.agents.len() || viewed_gone {
        state.switcher.close();
    }
    state.start_generating();
    let text = paste::expand(state.state_root.as_deref(), &text, &state.session_pastes);
    state.run_draft = Some(draft);
    vec![Effect::RunInput(text), Effect::RedrawNow]
}

pub const CRON_POLL: Duration = Duration::from_secs(1);

pub const BUSY: &str = "Busy";

pub const MCP_WAIT_VERB: &str = "Connecting to MCP servers";
pub const COMPACTING_VERB: &str = "Compacting conversation";
pub const SHELL_VERB: &str = "Running shell command";

pub const LEAN_WAIT_VERB: &str = "Preparing the Lean component…";

pub const KG_WAIT_VERB: &str = "Starting TinyKG";

pub fn verb_at(now_ms: u64) -> &'static str {
    VERBS[((now_ms & 0xffff) % VERBS.len() as u64) as usize]
}

fn nothing_to_pick(state: &mut UiState, local: Option<&str>) {
    let hint = match state
        .info
        .unbound
        .as_deref()
        .filter(|r| !r.trim().is_empty())
    {
        Some(reminder) => reminder.trim_end_matches('\n').to_string(),
        None => format!(
            "No provider has a key or sign-in: /login, or configure {}",
            local.unwrap_or(".env")
        ),
    };
    for line in hint.split('\n') {
        state.transcript.push(CellKind::Warning, line);
    }
    state.transcript.scroll_to_bottom();
}

pub fn refuse_unbound(state: &mut UiState, echo: &str) -> Option<Vec<Effect>> {
    let reminder = state.info.unbound.clone()?;
    if !echo.is_empty() {
        state.echo_user(echo);
    }
    let reminder = if reminder.trim().is_empty() {
        "No model is set up: /login, or configure .env".to_string()
    } else {
        reminder
    };
    for line in reminder.trim_end_matches('\n').split('\n') {
        state.transcript.push(CellKind::ResultDanger, line);
    }
    state.transcript.scroll_to_bottom();
    Some(vec![Effect::Redraw])
}

pub fn open_viewer(state: &mut UiState, now: Instant) -> Vec<Effect> {
    if state.viewer_debounce.note_and_suppress(now) {
        return Vec::new();
    }
    if state.share.on {
        return attach::read_transcript(state);
    }
    vec![Effect::Kernel(calls::Ask::Viewer)]
}

pub fn next_permission_mode(mode: &str, bypass_allowed: bool) -> &'static str {
    match reports::canonical_mode(mode) {
        "default" => "accept_edits",
        "acceptEdits" if bypass_allowed => "full_access",
        _ => "default",
    }
}

pub fn shell_command(text: &str) -> Option<String> {
    let trimmed = text.trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n'));
    let command = trimmed
        .strip_prefix('!')?
        .trim_matches(|c| c == ' ' || c == '\t');
    (!command.is_empty()).then(|| command.to_string())
}

pub fn shell_output_text(json: &str) -> String {
    let outer: serde_json::Value = serde_json::from_str(json).unwrap_or(serde_json::Value::Null);
    let hidden = |text: &str| text.starts_with(crate::transcript::tool_card::HIDDEN_OUTPUT_PREFIX);
    if let Some(serde_json::Value::String(text)) = outer.get("result")
        && hidden(text)
    {
        return text.clone();
    }
    if hidden(json) {
        return json.to_string();
    }
    let inner: serde_json::Value = match outer.get("result") {
        Some(serde_json::Value::String(s)) => {
            serde_json::from_str(s).unwrap_or(serde_json::Value::Null)
        }
        Some(v) => v.clone(),
        None => outer.clone(),
    };
    let field = |name: &str| {
        inner
            .get(name)
            .and_then(serde_json::Value::as_str)
            .unwrap_or("")
            .to_string()
    };
    let flag = |name: &str| inner.get(name) == Some(&serde_json::Value::Bool(true));
    if outer.get("interrupted") == Some(&serde_json::Value::Bool(true)) || flag("interrupted") {
        return SHELL_INTERRUPTED.to_string();
    }
    let backgrounded = flag("auto_backgrounded");
    let (stdout, stderr) = if backgrounded {
        ("partial_stdout", "partial_stderr")
    } else {
        ("stdout", "stderr")
    };
    let mut out = String::new();
    crate::transcript::tool_card::append_printable(&mut out, &field(stdout));
    crate::transcript::tool_card::append_printable(&mut out, &field(stderr));
    let mut out = out.trim_end_matches('\n').to_string();
    if backgrounded {
        if !out.is_empty() {
            out.push('\n');
        }
        out.push_str("Still running in the background");
        let job = field("job_id");
        if !job.is_empty() {
            out.push_str(" as ");
            crate::transcript::tool_card::append_printable(&mut out, &job);
        }
        out.push('.');
    }
    if out.is_empty() {
        return "(No output)".to_string();
    }
    out
}

const SHELL_INTERRUPTED: &str = "Interrupted";

fn shell_interrupted(json: &str) -> bool {
    let outer: serde_json::Value = serde_json::from_str(json).unwrap_or(serde_json::Value::Null);
    if outer.get("interrupted") == Some(&serde_json::Value::Bool(true)) {
        return true;
    }
    let inner: serde_json::Value = match outer.get("result") {
        Some(serde_json::Value::String(s)) => {
            serde_json::from_str(s).unwrap_or(serde_json::Value::Null)
        }
        Some(v) => v.clone(),
        None => outer,
    };
    inner.get("interrupted") == Some(&serde_json::Value::Bool(true))
}

pub fn steerable(text: &str, registered: impl FnOnce(&str) -> bool) -> bool {
    let trimmed = text.trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n'));
    if trimmed == "exit" || trimmed == "?" || trimmed.starts_with('!') {
        return false;
    }
    commands::slash(trimmed).is_none_or(|slash| !registered(slash.name))
}

fn registered(state: &UiState, name: &str) -> bool {
    commands::find(name).is_some() || skills::invocable(state, name)
}

fn note_unregistered(state: &mut UiState, text: &str) {
    let Some(hint) =
        commands::unregistered_hint(text, state.preview, |name| skills::invocable(state, name))
    else {
        return;
    };
    state.transcript.push(CellKind::WarnMark, &hint);
    state.transcript.scroll_to_bottom();
}

pub fn startup_effects(state: &UiState) -> Vec<Effect> {
    if state.is_metask_route()
        && state.credential_label.as_deref()
            != Some(crate::route::credentials::Origin::Flag.label())
    {
        vec![Effect::RefreshOffers]
    } else {
        Vec::new()
    }
}

pub fn prepare_startup_effects(state: &mut UiState, fx: Vec<Effect>) -> Vec<Effect> {
    settle_offers_first(state, fx)
}

pub fn open_picker(state: &mut UiState, filter: &str) -> Vec<Effect> {
    let mut remembered = state.remembered_efforts.clone();
    if let (Some(key), Some(effort)) = (state.current_model_key(), state.effort.as_deref()) {
        remembered.entry(key).or_insert_with(|| effort.to_string());
    }
    let mut picker =
        model_picker::Picker::open_with_remembered(state.offer_in_use.clone(), &remembered);
    if !filter.is_empty() {
        picker.on_paste(filter);
    }
    state.picker = Some(picker);
    fit_page_rows(state);
    openrouter::sync(state);
    let fresh = state
        .offers_refreshed_at
        .is_some_and(|at| state.clock.saturating_duration_since(at) < OFFERS_REFRESH_INTERVAL);
    if fresh {
        return vec![Effect::LoadOffers, Effect::Redraw];
    }
    vec![Effect::LoadOffers, Effect::RefreshOffers, Effect::Redraw]
}

fn offers_refreshed(state: &mut UiState, listed: Result<String, String>) -> Vec<Effect> {
    state.offers_awaited = gateway_list::Awaited::Nothing;
    state.offers_wait_shown = false;
    let fresh_complete = state.gateway_list.answered(&listed);
    state.offers_refreshed_at = fresh_complete.then_some(state.clock);
    let mut reconcile = Vec::new();
    let mut retired_fx = Vec::new();
    if let Ok(json) = &listed {
        reports::adopt_offers(state, json);
        reconcile = reports::reconcile_current_offer(state);
        if fresh_complete {
            retired_fx = retired_model::on_offers_refreshed(state, json);
        }
    }
    let mut fx = vec![Effect::Redraw];
    if state.picker.is_some() {
        fx.insert(0, Effect::LoadOffers);
    }
    fx.extend(reconcile);
    fx.extend(retired_fx);
    fx
}

fn picker_key(state: &mut UiState, key: KeyEvent) -> Vec<Effect> {
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    let foreign = key
        .modifiers
        .intersects(KeyModifiers::ALT | KeyModifiers::SUPER | KeyModifiers::META);
    if ctrl && !foreign && key.code == KeyCode::Char('l') {
        return vec![Effect::ClearAndRedraw];
    }
    let Some(mapped) = model_picker::key_from_event(key, true, true) else {
        return Vec::new();
    };
    let Some(picker) = &mut state.picker else {
        return Vec::new();
    };
    match picker.on_key(mapped) {
        model_picker::Outcome::Ignored => Vec::new(),
        model_picker::Outcome::Redraw => vec![Effect::Redraw],
        model_picker::Outcome::Closed => {
            if let Some(picker) = state.picker.take().filter(|p| p.receipt_on_cancel) {
                let name = picker
                    .current
                    .as_ref()
                    .and_then(|id| picker.offers.iter().find(|o| &o.offer_id == id))
                    .map(|o| o.display_name.clone())
                    .unwrap_or_else(|| state.info.model.clone());
                if !name.trim().is_empty() && state.info.unbound.is_none() {
                    state.close_segment();
                    state
                        .transcript
                        .push(CellKind::Notice, &crate::l10n::model_kept(&name));
                    state.transcript.scroll_to_bottom();
                }
            }
            vec![Effect::Redraw]
        }
        model_picker::Outcome::Commit(commit) => {
            retired_model::cancel_pending(state);
            if !state.share.accepts_work() {
                state.picker = None;
            }
            vec![Effect::SelectOffer(commit), Effect::Redraw]
        }
        model_picker::Outcome::Refresh => {
            picker.gateway_asked_again();
            vec![Effect::RefreshOffers, Effect::Redraw]
        }
        model_picker::Outcome::RetryList => {
            let mut fx = vec![Effect::RefreshOpenRouter(openrouter::Trigger::Retry)];
            if picker.gateway.unread_reason().is_some() {
                picker.gateway_asked_again();
                fx.push(Effect::RefreshOffers);
            }
            fx.push(Effect::Redraw);
            fx
        }
    }
}

fn model_selected(
    state: &mut UiState,
    commit: model_picker::Commit,
    result: Result<String, String>,
) -> Vec<Effect> {
    let mut reload = None;
    let mut extra = Vec::new();
    state.queued_switch_pending = false;
    match result {
        Ok(route) => {
            retired_model::cancel_pending(state);
            state.stale_kernel_offer = None;
            let picker_key = state.picker.as_ref().and_then(|p| {
                p.offers
                    .iter()
                    .find(|o| o.offer_id == commit.offer_id)
                    .map(model_picker::ModelKey::of)
            });
            state.picker = None;
            let prev_model = state.info.model.clone();
            let prev_offer = state.current_offer.as_ref().map(|o| o.offer_id.clone());
            reload = Some(reports::adopt_route(state, &route));
            state.offer_in_use = Some(commit.offer_id.clone());
            if state.current_offer.as_ref().map(|o| o.offer_id.as_str())
                != state.offer_in_use.as_deref()
            {
                state.current_offer = None;
                state.effort_levels = None;
            }
            state.info.model = commit.display_name.clone();
            if state.info.model != prev_model
                || state.current_offer.as_ref().map(|o| o.offer_id.as_str())
                    != prev_offer.as_deref()
            {
                state.context_window = None;
            }
            if let Some(key) = state.route_model.clone().or(picker_key) {
                state.route_model = Some(key.clone());
                if commit.scope != model_picker::Scope::Once {
                    match commit
                        .controls
                        .iter()
                        .find(|(id, _)| id == "reasoning_effort")
                        .map(|(_, v)| v.clone())
                    {
                        Some(effort) => {
                            state.remembered_efforts.insert(key, effort);
                        }
                        None => {
                            state.remembered_efforts.remove(&key);
                        }
                    }
                }
            }
            let level = commit
                .effort_label
                .as_deref()
                .or_else(|| {
                    commit
                        .controls
                        .iter()
                        .find(|(id, v)| id == "reasoning_effort" && !v.is_empty())
                        .map(|(_, v)| reports::effort_label(state, v))
                })
                .map(|label| crate::l10n::model_reasoning_suffix(&label))
                .unwrap_or_default();
            let text =
                crate::l10n::model_switched(&commit.display_name, &commit.scope.phrase(), &level);
            state.transcript.push(CellKind::Notice, &text);
            state.transcript.scroll_to_bottom();
            if let Some(PendingEffort::AfterSwitch(raw)) = state
                .pending_effort
                .take_if(|p| matches!(p, PendingEffort::AfterSwitch(_)))
            {
                state.pending_effort = Some(PendingEffort::AfterSwitchOffers(raw));
            }
        }
        Err(why) if why.starts_with("Busy") && state.is_generating() => {
            retired_model::cancel_pending(state);
            state.picker = None;
            state.close_segment();
            state.transcript.push(
                CellKind::Notice,
                &crate::l10n::model_switch_queued(&commit.display_name),
            );
            state.transcript.scroll_to_bottom();
            state.queued_commit = Some(commit);
            if let Some(PendingEffort::AfterSwitch(raw)) = state
                .pending_effort
                .take_if(|p| matches!(p, PendingEffort::AfterSwitch(_)))
            {
                state.pending_effort = Some(PendingEffort::Queued(raw));
                state.deferred_goal_after_run = None;
            }
        }
        Err(why) => {
            match &mut state.picker {
                Some(picker) => {
                    picker.notice = Some(crate::l10n::model_switch_failed_picker(&why));
                }
                None => {
                    state.close_segment();
                    state.transcript.push(
                        CellKind::ResultDanger,
                        &crate::l10n::model_switch_failed(&commit.display_name, &why),
                    );
                    state.transcript.scroll_to_bottom();
                }
            }
            if let Some(PendingEffort::AfterSwitch(raw)) = state
                .pending_effort
                .take_if(|p| matches!(p, PendingEffort::AfterSwitch(_)))
            {
                if state.current_offer.is_none() {
                    state.pending_effort = Some(PendingEffort::AfterSwitchOffers(raw));
                    reload = Some(Effect::LoadOffers);
                } else {
                    let effort_fx = commands::effort::apply(state, &raw, true);
                    let sent_effort = effort_fx.iter().any(|effect| {
                        matches!(
                            effect,
                            Effect::Kernel(calls::Ask::Slot {
                                slot: crate::kernel::Slot::SetReasoningEffort,
                                ..
                            })
                        )
                    });
                    extra.extend(effort_fx);
                    if !sent_effort
                        && state.effort.is_none()
                        && let Some(offer_id) = state.stale_kernel_offer.clone()
                    {
                        extra.push(reports::reconcile_effort_clear_request(offer_id, None));
                    }
                    extra.extend(finish_post_switch_turn(state));
                }
            } else if !state.is_generating()
                && state.effort.is_none()
                && let Some(offer_id) = state.stale_kernel_offer.clone()
            {
                extra.push(reports::reconcile_effort_clear_request(offer_id, None));
            }
        }
    }
    reload
        .into_iter()
        .chain([Effect::Redraw])
        .chain(extra)
        .collect()
}

fn selected_agent(state: &UiState) -> Option<&AgentJob> {
    state
        .switcher
        .sel
        .checked_sub(1)
        .and_then(|i| state.agents.get(i))
}

fn view_agent(state: &mut UiState) -> Vec<Effect> {
    if state.share.on && !state.share.accepts_work() {
        return attach::refuse_action(state);
    }
    let Some(id) = selected_agent(state).map(|a| a.id.clone()) else {
        state.switcher.view = agents::AgentView::Viewing;
        return vec![Effect::Redraw];
    };
    state.switcher.view = agents::AgentView::Viewing;
    state.switcher.commit_viewing(id.clone());
    vec![Effect::FetchAgentOutput(id), Effect::Redraw]
}

fn stop_agent(state: &mut UiState) -> Vec<Effect> {
    match selected_agent(state).filter(|a| a.running()) {
        Some(a) => {
            if state.share.on && !state.share.accepts_work() {
                return attach::refuse_action(state);
            }
            vec![
                Effect::StopAgent {
                    id: a.id.clone(),
                    desc: a.desc.clone(),
                },
                Effect::Redraw,
            ]
        }
        None => Vec::new(),
    }
}

fn agent_key(state: &mut UiState, key: KeyEvent) -> Option<Vec<Effect>> {
    use agents::AgentView;
    let count = state.agents.len();
    let plain = !key
        .modifiers
        .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT);
    if key.modifiers.contains(KeyModifiers::CONTROL) && matches!(key.code, KeyCode::Char('c' | 'l'))
    {
        return None;
    }
    match state.switcher.view {
        AgentView::List => {
            let fx = match key.code {
                KeyCode::Up => {
                    state.switcher.select_up();
                    vec![Effect::Redraw]
                }
                KeyCode::Down => {
                    state.switcher.select_down(count);
                    vec![Effect::Redraw]
                }
                KeyCode::Enter => {
                    if state.switcher.sel == 0 {
                        state.switcher.close();
                        vec![Effect::Redraw]
                    } else {
                        view_agent(state)
                    }
                }
                KeyCode::Esc => {
                    state.switcher.close();
                    vec![Effect::Redraw]
                }
                KeyCode::Char('x')
                    if plain && state.switcher.selection_active && state.switcher.sel > 0 =>
                {
                    stop_agent(state)
                }
                _ => Vec::new(),
            };
            Some(fx)
        }
        AgentView::Viewing => {
            let rows = view::agents::view_rows(state);
            let total = state
                .switcher
                .viewing_id
                .as_deref()
                .and_then(|id| state.switcher.output_for(id))
                .map(view::agents::output_total)
                .unwrap_or(0);
            let fx = match key.code {
                KeyCode::Up => {
                    state.switcher.select_up();
                    if state.switcher.sel == 0 {
                        state.switcher.view = AgentView::List;
                    }
                    vec![Effect::Redraw]
                }
                KeyCode::Down => {
                    state.switcher.select_down(count);
                    vec![Effect::Redraw]
                }
                KeyCode::Enter => {
                    if state.switcher.sel > 0 {
                        view_agent(state)
                    } else {
                        vec![Effect::Redraw]
                    }
                }
                KeyCode::PageUp => {
                    state.switcher.page_up(total, rows);
                    vec![Effect::Redraw]
                }
                KeyCode::PageDown => {
                    state.switcher.page_down(total, rows);
                    vec![Effect::Redraw]
                }
                KeyCode::Esc => {
                    state.switcher.view = AgentView::List;
                    vec![Effect::Redraw]
                }
                KeyCode::Char('x') if plain && state.switcher.sel > 0 => stop_agent(state),
                _ => Vec::new(),
            };
            Some(fx)
        }
        AgentView::Closed => {
            if count == 0
                || key
                    .modifiers
                    .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT | KeyModifiers::SHIFT)
            {
                return None;
            }
            if !state.is_generating() && key.code == KeyCode::Left && state.draft_is_empty() {
                state.switcher = agents::AgentSwitcher {
                    view: AgentView::List,
                    ..Default::default()
                };
                return Some(vec![Effect::Redraw]);
            }
            if state.is_generating()
                && key.code == KeyCode::Down
                && state.draft_is_empty()
                && state.slash_menu().is_empty()
                && state.at_menu().is_empty()
            {
                state.switcher = agents::AgentSwitcher {
                    view: AgentView::List,
                    selection_active: true,
                    sel: 1,
                    ..Default::default()
                };
                return Some(vec![Effect::Redraw]);
            }
            None
        }
    }
}

fn dialog_key(state: &mut UiState, key: KeyEvent, now: Instant) -> Vec<Effect> {
    let (cols, rows) = (state.width, state.height);
    let Some(dialog) = &mut state.dialog else {
        return Vec::new();
    };
    match dialog.handle_key(key, cols, rows) {
        DialogOutcome::Pending => vec![Effect::Redraw],
        DialogOutcome::EditNote(text) => vec![Effect::ExternalEdit {
            target: terminal::EditTarget::Note,
            text,
        }],
        DialogOutcome::Refused => {
            state.gate.close(now);
            vec![Effect::Redraw]
        }
        DialogOutcome::Done(answer) => {
            let tool = match &state.dialog {
                Some(Dialog::Permission(d)) => session_rule_name(&d.request.tool),
                _ => None,
            };
            state.dialog = None;
            let mut fx = Vec::new();
            if let (Some(tool), UiResponse::Permission { choice, .. }) = (tool, &answer) {
                remember_session_rule(state, &tool, *choice, &mut fx);
            }
            fx.push(Effect::Answer(answer));
            fx.push(Effect::Redraw);
            fx
        }
    }
}

const MCP_MODEL_NAME_MAX: usize = 64;

fn session_rule_name(tool: &crate::kernel::event::PermissionTool) -> Option<String> {
    if tool.namespace != "mcp" {
        return Some(tool.name.clone());
    }
    let server = tool.server.as_deref()?;
    let plain = |part: &str| {
        !part.is_empty()
            && !part.contains("__")
            && part
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
    };
    let rule = format!("mcp__{server}__{}", tool.name);
    (plain(server)
        && plain(&tool.name)
        && !server.ends_with('_')
        && !tool.name.starts_with('_')
        && rule.len() <= MCP_MODEL_NAME_MAX)
        .then_some(rule)
}

fn remember_session_rule(
    state: &mut UiState,
    tool: &str,
    choice: PermissionChoice,
    fx: &mut Vec<Effect>,
) {
    let push = |list: &mut Vec<String>| {
        if !list.iter().any(|r| r == tool) {
            list.push(tool.to_string());
        }
    };
    match choice {
        PermissionChoice::AllowSession | PermissionChoice::AllowTool => {
            push(&mut state.session_rules.allow);
            state.rules_dirty = true;
            fx.push(Effect::PersistAllowRule {
                places: state.permission_places.clone(),
                rule: tool.to_string(),
            });
        }
        PermissionChoice::DenySession | PermissionChoice::DenyTool => {
            push(&mut state.session_rules.deny)
        }
        PermissionChoice::AllowOnce | PermissionChoice::DenyOnce => {}
    }
}

fn dispatch_key(state: &mut UiState, key: KeyEvent, now: Instant) -> Vec<Effect> {
    if key.kind == KeyEventKind::Release {
        return Vec::new();
    }
    let key = pasted_escape_as_text(state, key, now);
    let key = pasted_tab_as_text(state, key, now);
    let plain_char = matches!(key.code, KeyCode::Char(_))
        && !key
            .modifiers
            .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT);
    let plain_enter = key.code == KeyCode::Enter && key.modifiers == KeyModifiers::NONE;
    if plain_char || plain_enter || state.dialog.is_some() || state.viewer.is_some() {
        return dispatch_key_inner(state, key, now);
    }
    let mut fx = settle_burst(state, now);
    fx.extend(dispatch_key_inner(state, key, now));
    fx
}

fn pasted_escape_as_text(state: &mut UiState, key: KeyEvent, now: Instant) -> KeyEvent {
    if key.code != KeyCode::Esc
        || key.modifiers != KeyModifiers::NONE
        || state.dialog.is_some()
        || state.viewer.is_some()
    {
        return key;
    }
    if state.composer.escape_is_pasted_at(now) {
        return KeyEvent {
            code: KeyCode::Char('\x1b'),
            ..key
        };
    }
    state.composer.note_escape(now);
    key
}

fn pasted_tab_as_text(state: &UiState, key: KeyEvent, now: Instant) -> KeyEvent {
    if key.code == KeyCode::Tab
        && key.modifiers == KeyModifiers::NONE
        && state.dialog.is_none()
        && state.viewer.is_none()
        && state.composer.burst_continues_at(now)
    {
        return KeyEvent {
            code: KeyCode::Char('\t'),
            ..key
        };
    }
    key
}

fn composer_step<T>(state: &mut UiState, step: impl FnOnce(&mut Composer) -> T) -> T {
    state
        .composer
        .fold_large_bursts_into(state.state_root.as_deref());
    let out = step(&mut state.composer);
    let folded = state.composer.take_folded();
    state.session_pastes.extend(folded);
    out
}

fn settle_burst(state: &mut UiState, now: Instant) -> Vec<Effect> {
    let before = state.composer.text().len();
    let fx = match composer_step(state, |c| c.flush_paste_burst_if_due(now)) {
        Flushed::Submitted(text) => submit_composed(state, text),
        Flushed::Idle | Flushed::Changed => Vec::new(),
    };
    composer_step(state, |c| c.flush_burst(now));
    if state.composer.text().len() != before {
        state.menu_sel = 0;
    }
    fx
}

fn text_entry(key: &KeyEvent) -> bool {
    match key.code {
        KeyCode::Char(_) => !key
            .modifiers
            .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT),
        KeyCode::Backspace => true,
        _ => false,
    }
}

fn scroll_key(state: &mut UiState, key: &KeyEvent) -> Vec<Effect> {
    let width = state.width;
    let body = state.transcript_height();
    match key.code {
        KeyCode::PageUp => state.transcript.page_up(width, body),
        KeyCode::PageDown => state.transcript.page_down(width, body),
        _ => state.transcript.scroll_to_bottom(),
    }
    vec![Effect::Redraw]
}

fn dispatch_key_inner(state: &mut UiState, key: KeyEvent, now: Instant) -> Vec<Effect> {
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    if state.debug_keys {
        match key.code {
            KeyCode::F(12) => return vec![Effect::KernelAdvance, Effect::Redraw],
            KeyCode::F(9) => {
                return vec![Effect::WriteStderr(
                    "stderr: a stray line written by another thread".to_string(),
                )];
            }
            _ => {}
        }
    }
    if ctrl && key.code == KeyCode::Char('l') {
        return vec![Effect::ClearAndRedraw];
    }
    if ctrl && key.code == KeyCode::Char('z') {
        return if cfg!(unix) {
            vec![Effect::Suspend]
        } else {
            Vec::new()
        };
    }
    if let Some(viewer) = &mut state.viewer {
        return match viewer.key(key, state.width, state.height) {
            viewer::Step::None => Vec::new(),
            viewer::Step::Redraw => vec![Effect::Redraw],
            viewer::Step::Done => {
                state.viewer = None;
                state.viewer_debounce.note_closed(now);
                vec![Effect::ClearAndRedraw]
            }
        };
    }
    if let Some(dialog) = &mut state.dialog {
        if ctrl && key.code == KeyCode::Char('c') {
            let answer = dialog.cancel_response();
            state.dialog = None;
            stopping::began(state);
            return vec![Effect::Answer(answer), Effect::Abort, Effect::Redraw];
        }
        let bypass = dialog.bypasses_gate(&key);
        let mut fx = Vec::new();
        if let Some(held) = state.gate.release(now) {
            fx.extend(dialog_key(state, held, now));
            if state.dialog.is_none() {
                return fx;
            }
        }
        if bypass {
            fx.extend(dialog_key(state, key, now));
            return fx;
        }
        if state.dialog.as_ref().is_some_and(Dialog::takes_text) && text_entry(&key) {
            if let Some(held) = state.gate.take_held() {
                fx.extend(dialog_key(state, held, now));
                if state.dialog.is_none() {
                    return fx;
                }
                if !state.dialog.as_ref().is_some_and(Dialog::takes_text) {
                    state.gate.close(now);
                    return fx;
                }
            }
            fx.extend(dialog_key(state, key, now));
            return fx;
        }
        match state.gate.key(key, now) {
            gate::Admit::Refused | gate::Admit::Held | gate::Admit::Burst => {}
            gate::Admit::Key(key) => fx.extend(dialog_key(state, key, now)),
        }
        return fx;
    }
    if state.ctrl_x {
        state.ctrl_x = false;
        if ctrl && key.code == KeyCode::Char('k') {
            if state.share.on && !state.share.accepts_work() {
                return attach::refuse_action(state);
            }
            return vec![Effect::KillBackground];
        }
        return vec![Effect::Redraw];
    } else if ctrl
        && key.code == KeyCode::Char('x')
        && state.help_dialog.is_none()
        && state.skills_dialog.is_none()
        && state.resume_picker.is_none()
        && state.login_dialog.is_none()
        && state.metask_dialog.is_none()
        && state.metask_kept.is_none()
        && state.picker.is_none()
        && !state.teamwork.as_ref().is_some_and(|p| p.shows_dialog())
    {
        state.ctrl_x = true;
        return Vec::new();
    }
    if let Some(help) = &mut state.help_dialog {
        return match help.key_for(key, state.height as usize, state.width as usize) {
            help::Step::None => Vec::new(),
            help::Step::Redraw => vec![Effect::Redraw],
            help::Step::Done => {
                state.help_dialog = None;
                state.close_segment();
                state
                    .transcript
                    .push(CellKind::ResultDim, crate::l10n::help_dismissed());
                state.transcript.scroll_to_bottom();
                vec![Effect::Redraw]
            }
        };
    }
    if (state.login_dialog.is_some() || state.metask_dialog.is_some())
        && key.code == KeyCode::Char('y')
        && key.modifiers.contains(KeyModifiers::CONTROL)
    {
        return crate::view::overlay_link(state)
            .map(|url| vec![Effect::CopyText(url)])
            .unwrap_or_default();
    }
    if let Some(dialog) = &mut state.login_dialog {
        let action = dialog.key(key);
        return login_flow::apply(state, action);
    }
    if state.metask_kept.is_some() {
        return metask::kept_key(state, key);
    }
    if let Some(dialog) = &mut state.metask_dialog {
        let action = dialog.key(key);
        return metask::apply(state, action);
    }
    if let Some(dialog) = &mut state.skills_dialog {
        let step = dialog.key(key);
        dialog.scroll_into_view(skills::list_rows(state.height as usize));
        return match step {
            skills::Step::None => Vec::new(),
            skills::Step::Redraw => vec![Effect::Redraw],
            skills::Step::Done => reports::close_skills(state),
        };
    }
    if state.resume_picker.is_some() {
        return sessions::key(state, key);
    }
    if let Some(fx) = teamwork::key(state, key) {
        return fx;
    }
    if state.picker.is_some() {
        return picker_key(state, key);
    }
    if state.share.on
        && let Some(fx) = attach::key(state, key)
    {
        return fx;
    }
    if ctrl && key.code == KeyCode::Char('o') {
        return open_picker(state, "");
    }
    if state.search.is_some() {
        return search_key(state, key);
    }
    if let Some(fx) = agent_key(state, key) {
        return fx;
    }
    match key.code {
        KeyCode::Char('g') if ctrl && !state.is_generating() => {
            return vec![Effect::ExternalEdit {
                target: terminal::EditTarget::Draft,
                text: state.composer.text().to_string(),
            }];
        }
        KeyCode::BackTab => {
            let from = state
                .pending_mode
                .as_deref()
                .unwrap_or(&state.info.permission_mode);
            return vec![Effect::SetPermissionMode(
                next_permission_mode(from, !state.info.bypass_disabled).to_string(),
            )];
        }
        KeyCode::Char('r') if ctrl => {
            if !state.is_generating() {
                state.help_open = false;
                state.search = Some(Search::default());
                return vec![Effect::Redraw];
            }
            return Vec::new();
        }
        KeyCode::Char('t') if ctrl => {
            state.task_list_visible = !state.task_list_visible;
            return vec![Effect::Redraw];
        }
        KeyCode::PageUp | KeyCode::PageDown if menu_open(state) => return Vec::new(),
        KeyCode::PageUp | KeyCode::PageDown => return scroll_key(state, &key),
        KeyCode::End if ctrl => return scroll_key(state, &key),
        _ => {}
    }
    let plain = !key
        .modifiers
        .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT);
    if plain
        && key.code == KeyCode::Char('?')
        && state.draft_is_empty()
        && !state.composer.burst_pending()
    {
        state.help_open = !state.help_open;
        return vec![Effect::Redraw];
    }
    if state.help_open {
        state.help_open = false;
        if key.code == KeyCode::Esc {
            return vec![Effect::Redraw];
        }
    }
    if !state.ctrl_enter_works
        && state.is_generating()
        && state.draft_is_empty()
        && !state.composer.burst_pending()
        && key.code == KeyCode::Tab
        && key.modifiers == KeyModifiers::NONE
        && let Some(fx) = steer_next_queued(state)
    {
        state.press = None;
        return fx;
    }
    if let Some(fx) = menu_key(state, key) {
        return fx;
    }
    let pressed = state.press.map(|p| p.kind);
    let ctrl_enter = key.code == KeyCode::Enter && key.modifiers == KeyModifiers::CONTROL;
    match key.code {
        KeyCode::Char('c') if ctrl => {
            if state.is_generating() {
                state.press = None;
                if stopping::current(state).is_some() {
                    return stopping::exit_asked(state, stopping::ExitKey::CtrlC);
                }
                state.set_draft("");
                state.history_pos = None;
                state.history_browsing = false;
                state.history_stash_menu_dismissed = None;
                state.menu_dismissed = None;
                return stopping::exit_asked(state, stopping::ExitKey::CtrlC);
            }
            if state.arm(PressKind::ExitCtrlC) {
                return vec![Effect::Quit];
            }
            state.set_draft("");
            state.history_pos = None;
            state.history_browsing = false;
            state.history_stash_menu_dismissed = None;
            state.menu_dismissed = None;
            return vec![Effect::Redraw];
        }
        KeyCode::Char('d') if ctrl && state.draft_is_empty() && state.is_generating() => {
            state.press = None;
            return stopping::exit_asked(state, stopping::ExitKey::CtrlD);
        }
        KeyCode::Char('d') if ctrl && state.draft_is_empty() => {
            if state.arm(PressKind::ExitCtrlD) {
                return vec![Effect::Quit];
            }
            return vec![Effect::Redraw];
        }
        KeyCode::Esc => {
            if state.is_generating() {
                state.press = None;
                if stopping::current(state).is_some() {
                    return vec![Effect::RedrawNow];
                }
                stopping::began(state);
                return vec![Effect::Abort, Effect::RedrawNow];
            }
            if state.draft_is_empty() {
                return feedback::cancel_by_key(state).unwrap_or_default();
            }
            if state.arm(PressKind::ClearInput) {
                if !state.composer.is_empty() {
                    let draft = state.draft_text();
                    state.push_history(&draft);
                } else {
                    state.history_pos = None;
                    state.history_browsing = false;
                    state.history_stash_menu_dismissed = None;
                }
                state.menu_dismissed = None;
                state.set_draft("");
            }
            return vec![Effect::Redraw];
        }
        KeyCode::Enter
            if ctrl_enter
                && state.is_generating()
                && state.draft_is_empty()
                && !state.composer.burst_pending() =>
        {
            state.press = None;
            return steer_next_queued(state).unwrap_or_default();
        }
        KeyCode::Enter
            if key.modifiers == KeyModifiers::NONE
                && !state.is_generating()
                && state.composer.is_empty()
                && !state.composer.burst_pending()
                && feedback::awaiting_yes_or_no(state) =>
        {
            state.press = None;
            return submit(state, String::new());
        }
        _ => {}
    }
    if pressed.is_some() {
        state.press = None;
    }
    if !ctrl && let Some(fx) = history_key(state, key) {
        return fx;
    }
    let erases_back = key.code == KeyCode::Backspace
        || (key.code == KeyCode::Char('h') && key.modifiers == KeyModifiers::CONTROL);
    if state.shell_mode && state.composer.is_empty() && erases_back {
        state.history_browsing = false;
        state.leave_shell_mode();
        return vec![Effect::Redraw];
    }
    if submits_forget_row(state, &key) {
        return vec![Effect::Redraw];
    }
    let before = state.composer.text().len();
    let before_cursor = state.composer.cursor();
    let before_shell = state.shell_mode;
    let before_burst = state.composer.burst_pending();
    if plain && matches!(key.code, KeyCode::Char(_)) {
        state.paste_hint = false;
    }
    let action = composer_step(state, |c| c.handle_key(key, now));
    if let Some(shell) = state.composer.take_mode_restored() {
        state.shell_mode = shell;
    }
    let after = state.composer.text().len();
    if after != before {
        state.menu_sel = 0;
    }
    if after != before
        || state.composer.cursor() != before_cursor
        || state.shell_mode != before_shell
        || state.composer.burst_pending() != before_burst
        || matches!(
            key.code,
            KeyCode::Left
                | KeyCode::Right
                | KeyCode::Home
                | KeyCode::End
                | KeyCode::Backspace
                | KeyCode::Delete
                | KeyCode::Char(_)
        )
    {
        state.history_browsing = false;
    }
    if ctrl && matches!(key.code, KeyCode::Char('u' | 'k' | 'w')) && after < before {
        state.paste_hint = true;
    }
    if ctrl && key.code == KeyCode::Char('y') {
        state.paste_hint = false;
    }
    match action {
        ComposerAction::Submitted(text) => submit_composed(state, text),
        ComposerAction::None => vec![Effect::Redraw],
    }
}

fn submit_composed(state: &mut UiState, text: String) -> Vec<Effect> {
    state.history_pos = None;
    state.history_browsing = false;
    state.history_stash_menu_dismissed = None;
    state.menu_dismissed = None;
    let text = if std::mem::take(&mut state.shell_mode) {
        state.composer.set_shell_raw(false);
        format!("!{text}")
    } else {
        text
    };
    submit(state, text)
}

impl UiState {
    pub fn menus_visible(&self) -> bool {
        self.dialog.is_none() && self.menu_dismissed.as_deref() != Some(self.composer.text())
    }

    pub fn slash_menu(&self) -> Vec<complete::SlashCmd> {
        if !self.menus_visible() || self.shell_mode {
            return Vec::new();
        }
        let modes = complete::mode_argument_matches(self.composer.text());
        if !modes.is_empty() {
            return modes
                .into_iter()
                .filter(|c| c.enabled(self.preview))
                .collect();
        }
        let rows: Vec<complete::SlashCmd> = self
            .skill_rows
            .iter()
            .chain(self.slash_rows.iter())
            .copied()
            .collect();
        complete::slash_matches_with(self.composer.text(), &rows)
            .into_iter()
            .filter(|c| c.enabled(self.preview) && attach::offers_command(self, c.name))
            .collect()
    }

    fn settle_menu(&mut self) {
        if self
            .menu_dismissed
            .as_deref()
            .is_some_and(|dismissed| dismissed != self.composer.text())
        {
            self.menu_dismissed = None;
        }
        let slash = self.slash_menu().len();
        let (kind, len) = if slash > 0 {
            (complete::MenuKind::Slash, slash)
        } else {
            (complete::MenuKind::At, self.at_menu().len())
        };
        self.menu_frame = self.menu_frame.follow(kind, len, self.menu_sel);
    }

    pub fn at_menu(&self) -> Vec<String> {
        if !self.menus_visible() || self.shell_mode || !self.slash_menu().is_empty() {
            return Vec::new();
        }
        let text = self.composer.text();
        let cursor = self.composer.cursor();
        if !complete::at_menu_active(text, cursor) {
            return Vec::new();
        }
        complete::at_candidates(
            text,
            cursor,
            std::path::Path::new(&self.info.cwd),
            self.preview,
        )
        .candidates
    }

    pub fn draft_text(&self) -> String {
        if self.shell_mode {
            format!("!{}", self.composer.text())
        } else {
            self.composer.text().to_string()
        }
    }

    pub fn draft_is_empty(&self) -> bool {
        !self.shell_mode && self.composer.is_empty()
    }

    pub fn set_draft(&mut self, text: &str) {
        self.shell_mode = false;
        self.composer.set_text(text);
        self.composer.set_shell_raw(false);
        self.normalize_shell();
    }

    pub fn set_draft_restored(&mut self, text: &str) {
        self.shell_mode = false;
        if let Some(body) = text.strip_prefix('!')
            && self.dialog.is_none()
        {
            self.composer
                .set_text_with_pastes(body, &self.session_pastes);
            self.composer.set_shell_raw(true);
            self.shell_mode = true;
            return;
        }
        self.composer
            .set_text_with_pastes(text, &self.session_pastes);
        self.composer.set_shell_raw(false);
    }

    fn normalize_shell(&mut self) {
        if self.dialog.is_some() || self.shell_mode {
            return;
        }
        if self.composer.text().starts_with('!') {
            let cursor = self.composer.cursor().saturating_sub(1);
            self.composer.replace_range_recorded(0..1, "", cursor);
            self.composer.set_shell_raw(true);
            self.shell_mode = true;
        }
    }

    fn leave_shell_mode(&mut self) {
        let text = self.composer.text().to_string();
        let cursor = self.composer.cursor();
        self.composer.apply_draft(&text, cursor, false);
        self.shell_mode = false;
    }

    fn replace_draft(&mut self, start: usize, end: usize, with: &str) {
        self.composer
            .replace_range_recorded(start..end, with, start + with.len());
    }
}

fn plain_key(key: &KeyEvent) -> bool {
    !key.modifiers
        .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT | KeyModifiers::SHIFT)
}

fn menu_key(state: &mut UiState, key: KeyEvent) -> Option<Vec<Effect>> {
    if state.dialog.is_some() || !plain_key(&key) || state.composer.burst_pending() {
        return None;
    }
    let replying = state.is_generating();
    let slash = state.slash_menu();
    if !slash.is_empty() {
        let n = slash.len();
        let sel = state.menu_sel.min(n - 1);
        match key.code {
            KeyCode::Esc if !replying => {
                state.menu_dismissed = Some(state.composer.text().to_string());
                return Some(vec![Effect::Redraw]);
            }
            KeyCode::Down => state.menu_sel = (sel + 1) % n,
            KeyCode::Up => state.menu_sel = if sel == 0 { n - 1 } else { sel - 1 },
            KeyCode::Tab => {
                let row = slash[sel];
                let text = complete::slash_line(&row);
                state.set_draft(&text);
                state.history_browsing = false;
                if row.arg_of == login::FORGET_PARENT {
                    state.forget_fill = Some((state.clock, text));
                }
                state.menu_sel = 0;
            }
            KeyCode::Enter => {
                let cmd = slash[sel];
                let forget = cmd.arg_of == login::FORGET_PARENT;
                let fill = cmd.requires_args() || (forget && state.composer.text() != cmd.name);
                if !fill && forget && forget_blocked(state, cmd.name) {
                    return Some(vec![Effect::Redraw]);
                }
                state.menu_sel = 0;
                if fill {
                    let text = complete::slash_line(&cmd);
                    state.set_draft(&text);
                    state.history_browsing = false;
                    if forget {
                        state.forget_fill = Some((state.clock, text));
                    }
                } else {
                    state.set_draft("");
                    state.history_pos = None;
                    state.history_browsing = false;
                    state.history_stash_menu_dismissed = None;
                    state.menu_dismissed = None;
                    return Some(submit(state, cmd.name.to_string()));
                }
            }
            _ => return None,
        }
        return Some(vec![Effect::Redraw]);
    }
    let at = state.at_menu();
    if !at.is_empty() {
        let n = at.len();
        let sel = state.menu_sel.min(n - 1);
        match key.code {
            KeyCode::Esc if !replying => {
                state.menu_dismissed = Some(state.composer.text().to_string());
                return Some(vec![Effect::Redraw]);
            }
            KeyCode::Down => state.menu_sel = (sel + 1) % n,
            KeyCode::Up => state.menu_sel = if sel == 0 { n - 1 } else { sel - 1 },
            KeyCode::Enter | KeyCode::Tab => {
                let cursor = state.composer.cursor();
                let found = complete::at_candidates(
                    state.composer.text(),
                    cursor,
                    std::path::Path::new(&state.info.cwd),
                    state.preview,
                );
                let start = found.replace_start.min(cursor);
                let inserted = complete::path_text(
                    &found.prefix,
                    &at[sel],
                    found.quoted,
                    !at[sel].ends_with('/'),
                );
                if key.code == KeyCode::Enter && state.composer.text()[start..cursor] == inserted {
                    return None;
                }
                state.replace_draft(start, cursor, &inserted);
                state.history_browsing = false;
                state.menu_sel = 0;
            }
            _ => return None,
        }
        return Some(vec![Effect::Redraw]);
    }
    if key.code == KeyCode::Tab {
        state.history_browsing = false;
        tab_complete(state);
        return Some(vec![Effect::Redraw]);
    }
    None
}

pub fn search_history(history: &[String], query: &str) -> Option<String> {
    search_history_nth(history, query, 0)
}

fn search_history_nth(history: &[String], query: &str, skip: usize) -> Option<String> {
    if query.is_empty() {
        return None;
    }
    history
        .iter()
        .rev()
        .filter(|e| e.contains(query))
        .nth(skip)
        .cloned()
}

fn search_older(state: &mut UiState) {
    let Some(search) = &mut state.search else {
        return;
    };
    let next = search.skip + 1;
    if let Some(found) = search_history_nth(&state.history, &search.query, next) {
        search.skip = next;
        search.matched = Some(found);
    }
}

fn search_append(state: &mut UiState, text: &str) {
    let Some(search) = &mut state.search else {
        return;
    };
    search.query.push_str(text);
    search.skip = 0;
    search.matched = search_history(&state.history, &search.query);
}

fn menu_open(state: &UiState) -> bool {
    !state.slash_menu().is_empty() || !state.at_menu().is_empty()
}

fn search_key(state: &mut UiState, key: KeyEvent) -> Vec<Effect> {
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    let alt = key.modifiers.contains(KeyModifiers::ALT);
    match key.code {
        KeyCode::Enter => {
            if let Some(found) = state.search.take().and_then(|s| s.matched) {
                state.history_pos = None;
                state.history_browsing = false;
                state.history_stash_menu_dismissed = None;
                state.set_draft(&found);
                state.menu_dismissed = Some(state.composer.text().to_string());
            }
        }
        KeyCode::Esc
        | KeyCode::Up
        | KeyCode::Down
        | KeyCode::Left
        | KeyCode::Right
        | KeyCode::Home
        | KeyCode::End => state.search = None,
        KeyCode::Char('c') if ctrl => state.search = None,
        KeyCode::Char('b' | 'f') if alt => state.search = None,
        KeyCode::Backspace => {
            if let Some(search) = &mut state.search {
                search.query.pop();
                search.skip = 0;
                search.matched = search_history(&state.history, &search.query);
            }
        }
        KeyCode::Char('r') if ctrl => search_older(state),
        KeyCode::Char(c) if !ctrl && !alt => search_append(state, &c.to_string()),
        _ => return Vec::new(),
    }
    vec![Effect::Redraw]
}

fn tab_complete(state: &mut UiState) {
    let cursor = state.composer.cursor();
    let cwd = std::path::Path::new(&state.info.cwd);
    let found = if state.shell_mode {
        complete::shell_path_candidates(state.composer.text(), cursor, cwd)
    } else {
        complete::compute(state.composer.text(), cursor, cwd, state.preview)
    };
    if found.candidates.is_empty() {
        return;
    }
    let start = found.replace_start.min(cursor);
    if found.candidates.len() == 1 {
        let only = &found.candidates[0];
        let with = if found.path {
            complete::path_text(&found.prefix, only, found.quoted, !only.ends_with('/'))
        } else {
            only.clone()
        };
        state.replace_draft(start, cursor, &with);
        return;
    }
    let prefix = complete::common_prefix(&found.candidates).to_string();
    let with = if found.path {
        complete::path_text(&found.prefix, &prefix, found.quoted, false)
    } else {
        prefix
    };
    if with.len() > cursor - start {
        state.replace_draft(start, cursor, &with);
    }
    let listing: String = found.candidates.iter().map(|c| format!("  {c}")).collect();
    state.transcript.push(CellKind::Notice, &listing);
    state.transcript.scroll_to_bottom();
}

fn history_key(state: &mut UiState, key: KeyEvent) -> Option<Vec<Effect>> {
    if key.modifiers != KeyModifiers::NONE {
        return None;
    }
    let (row, rows) = state
        .composer
        .cursor_row(crate::view::input_width(state.width));
    match key.code {
        KeyCode::Up if !state.history.is_empty() && (state.history_browsing || row == 0) => {
            let pos = match state.history_pos {
                None => {
                    state.history_stash = state.draft_text();
                    state.history_stash_menu_dismissed = state.menu_dismissed.clone();
                    state.history.len() - 1
                }
                Some(0) => {
                    return if state.history_browsing {
                        Some(vec![Effect::Redraw])
                    } else {
                        Some(Vec::new())
                    };
                }
                Some(p) => p - 1,
            };
            state.history_pos = Some(pos);
            state.history_browsing = true;
            let entry = state.history[pos].clone();
            state.set_draft(&entry);
            state.menu_dismissed = Some(state.composer.text().to_string());
            Some(vec![Effect::Redraw])
        }
        KeyCode::Down
            if state.history_pos.is_some() && (state.history_browsing || row + 1 >= rows) =>
        {
            let pos = state.history_pos.unwrap_or(0) + 1;
            if pos >= state.history.len() {
                state.history_pos = None;
                state.history_browsing = false;
                let stash = std::mem::take(&mut state.history_stash);
                let dismissed = state.history_stash_menu_dismissed.take();
                state.set_draft(&stash);
                state.menu_dismissed = dismissed;
            } else {
                state.history_pos = Some(pos);
                state.history_browsing = true;
                let entry = state.history[pos].clone();
                state.set_draft(&entry);
                state.menu_dismissed = Some(state.composer.text().to_string());
            }
            Some(vec![Effect::Redraw])
        }
        _ => None,
    }
}
