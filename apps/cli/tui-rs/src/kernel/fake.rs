use std::time::Duration;

use super::CoreEvent;
use super::Kernel;
use super::KernelMsg;
use super::KernelSink;
use super::RunEnd;
use super::RunOutcome;
use super::ScriptAction;
use super::SessionInfo;
use super::StopReason;
use super::UiRequest;
use super::UiResponse;
use super::event::AskQuestion;
use super::event::Disposition;
use super::event::InputAdopted;
use super::event::PermissionChoice;
use super::event::PermissionRequest;
use super::event::PermissionTool;
use super::event::Segment;
use super::event::SegmentEnd;
use super::event::ToolResult;
use super::event::ToolStart;
use super::event::Usage;

pub const CALLBACK_PANIC: &str = "demo script panicked inside a kernel callback";
const WIND_DOWN_CHECK: Duration = Duration::from_millis(20);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Pace {
    Manual,
    Instant,
    Auto(Duration),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    User(String),
    Segment(String),
    Stream(String),
    Think(String),
    Tool {
        name: String,
        input: String,
    },
    Result {
        content: String,
        is_error: bool,
    },
    Usage {
        input: u64,
        output: u64,
    },
    Permission {
        tool: String,
        args: String,
        hard: bool,
        reason: Option<String>,
        server: Option<String>,
    },
    Ask(Vec<AskQuestion>),
    AwaitInput,
    Adopt,
    End {
        outcome: RunOutcome,
        error: Option<String>,
        stop: Option<StopReason>,
        turns: u32,
        tool_calls: u32,
    },
    Notice(String),
    SessionTitle(String),
    Tasks(String),
    Event(CoreEvent),
    PollEvent(CoreEvent),
    LeanWait(bool),
    Stderr(String),
    Panic,
    CallbackPanic,
    Stuck,
}

#[derive(Debug, Clone)]
pub struct Script {
    pub steps: Vec<Step>,
    pub pace: Option<Pace>,
    pub cycle: bool,
    pub startup: Option<Duration>,
    pub refuse_new_session: Option<String>,
    pub sessions: Option<String>,
    pub saved_sessions: Vec<(String, String)>,
    pub held_sessions: Vec<(String, String, String)>,
    pub sharing: bool,
    pub exit_unsaved: bool,
    pub exit_hangs: bool,
    pub exit_takes: Option<Duration>,
}

impl Script {
    pub fn parse(source: &str) -> Result<Self, String> {
        let mut steps = Vec::new();
        let mut pace = None;
        let mut startup = None;
        let mut refuse_new_session = None;
        let mut sessions = None;
        let mut saved_sessions = Vec::new();
        let mut held_sessions = Vec::new();
        let mut sharing = false;
        let mut exit_unsaved = false;
        let mut exit_hangs = false;
        let mut exit_takes = None;
        for (no, raw) in source.lines().enumerate() {
            let line = raw.trim_end_matches('\r');
            if line.trim().is_empty() || line.starts_with('#') {
                continue;
            }
            let (word, rest) = line.split_once(' ').unwrap_or((line, ""));
            let err = |msg: &str| format!("line {}: {msg}", no + 1);
            let step = match word {
                "pace" => {
                    pace = Some(parse_pace(rest).ok_or_else(|| err("bad pace"))?);
                    continue;
                }
                "startup" => {
                    let ms = rest.trim().parse().map_err(|_| err("bad startup"))?;
                    startup = Some(Duration::from_millis(ms));
                    continue;
                }
                "refuse-new-session" => {
                    refuse_new_session = Some(unescape(rest));
                    continue;
                }
                "sessions" => {
                    serde_json::from_str::<serde_json::Value>(rest)
                        .map_err(|e| err(&format!("bad sessions: {e}")))?;
                    sessions = Some(rest.to_string());
                    continue;
                }
                "saved-session" => {
                    let (id, text) = rest
                        .split_once(' ')
                        .ok_or_else(|| err("saved-session needs an id and a text"))?;
                    saved_sessions.push((id.to_string(), unescape(text)));
                    continue;
                }
                "sharing" => {
                    sharing = true;
                    continue;
                }
                "exit-unsaved" => {
                    exit_unsaved = true;
                    continue;
                }
                "exit-hangs" => {
                    exit_hangs = true;
                    continue;
                }
                "exit-takes" => {
                    let ms = rest
                        .parse()
                        .map_err(|_| err("exit-takes needs milliseconds"))?;
                    exit_takes = Some(Duration::from_millis(ms));
                    continue;
                }
                "held-session" => {
                    let mut parts = rest.splitn(3, ' ');
                    let (Some(id), Some(product), Some(text)) =
                        (parts.next(), parts.next(), parts.next())
                    else {
                        return Err(err("held-session needs an id, a product and a text"));
                    };
                    held_sessions.push((id.to_string(), product.to_string(), unescape(text)));
                    continue;
                }
                "user" => Step::User(unescape(rest)),
                "assistant" | "code" | "table" => Step::Segment(unescape(rest)),
                "stream" => Step::Stream(unescape(rest)),
                "think" => Step::Think(unescape(rest)),
                "tool" => {
                    let (name, input) = rest.split_once(' ').unwrap_or((rest, ""));
                    Step::Tool {
                        name: name.to_string(),
                        input: unescape(input),
                    }
                }
                "result" => Step::Result {
                    content: unescape(rest),
                    is_error: false,
                },
                "error" => Step::Result {
                    content: unescape(rest),
                    is_error: true,
                },
                "usage" => {
                    let mut it = rest.split_whitespace().map(str::parse::<u64>);
                    match (it.next(), it.next()) {
                        (Some(Ok(input)), Some(Ok(output))) => Step::Usage { input, output },
                        _ => return Err(err("usage needs two numbers")),
                    }
                }
                "permission" | "permission-hard" | "permission-credential" => {
                    let (tool, args) = rest.split_once(' ').unwrap_or((rest, ""));
                    Step::Permission {
                        tool: tool.to_string(),
                        args: unescape(args),
                        hard: word != "permission",
                        reason: (word == "permission-credential")
                            .then(|| "credential_to_file".to_string()),
                        server: None,
                    }
                }
                "permission-mcp" => {
                    let (server, rest) = rest.split_once(' ').unwrap_or((rest, ""));
                    let (tool, args) = rest.split_once(' ').unwrap_or((rest, ""));
                    Step::Permission {
                        tool: tool.to_string(),
                        args: unescape(args),
                        hard: false,
                        reason: None,
                        server: Some(server.to_string()),
                    }
                }
                "ask" => Step::Ask(
                    serde_json::from_str(rest).map_err(|e| err(&format!("bad ask json: {e}")))?,
                ),
                "await-input" => Step::AwaitInput,
                "end" => {
                    let (kind, msg) = rest.split_once(' ').unwrap_or((rest, ""));
                    let mut nums = msg.split_whitespace().map(str::parse::<u32>);
                    let turns = nums.next().and_then(Result::ok).unwrap_or(0);
                    let tool_calls = nums.next().and_then(Result::ok).unwrap_or(0);
                    let stop = match kind {
                        "max_turns" => Some(StopReason::MaxTurns),
                        "tool_error" => Some(StopReason::ToolError),
                        "api_error" => Some(StopReason::ApiError),
                        "tool_loop" => Some(StopReason::ToolLoop),
                        "budget" => Some(StopReason::Budget),
                        "stopped_aborted" => Some(StopReason::Aborted),
                        _ => None,
                    };
                    let outcome = match kind {
                        "" | "completed" => RunOutcome::Completed,
                        "aborted" => RunOutcome::Aborted,
                        "failed" => RunOutcome::Failed,
                        _ if stop.is_some() => RunOutcome::Completed,
                        _ => return Err(err("bad end")),
                    };
                    Step::End {
                        outcome,
                        error: (stop.is_none() && !msg.is_empty()).then(|| unescape(msg)),
                        stop,
                        turns,
                        tool_calls,
                    }
                }
                "notice" => Step::Notice(unescape(rest)),
                "session-title" => Step::SessionTitle(unescape(rest)),
                "adopt" => Step::Adopt,
                "tasks" => Step::Tasks(rest.to_string()),
                "event" => Step::Event(CoreEvent::decode(rest).map_err(|e| err(&e))?),
                "poll-event" => Step::PollEvent(CoreEvent::decode(rest).map_err(|e| err(&e))?),
                "lean-wait" => match rest.trim() {
                    "on" => Step::LeanWait(true),
                    "off" => Step::LeanWait(false),
                    _ => return Err(err("lean-wait takes on or off")),
                },
                "stderr" => Step::Stderr(unescape(rest)),
                "panic" => Step::Panic,
                "callback-panic" => Step::CallbackPanic,
                "stuck" => Step::Stuck,
                other => return Err(err(&format!("unknown step `{other}`"))),
            };
            steps.push(step);
        }
        Ok(Self {
            steps,
            pace,
            cycle: false,
            startup,
            refuse_new_session,
            sessions,
            saved_sessions,
            held_sessions,
            sharing,
            exit_unsaved,
            exit_hangs,
            exit_takes,
        })
    }

    pub fn builtin() -> Self {
        let mut script = Self::parse(BUILTIN).unwrap_or(Self {
            steps: Vec::new(),
            pace: None,
            cycle: false,
            startup: None,
            refuse_new_session: None,
            sessions: None,
            saved_sessions: Vec::new(),
            held_sessions: Vec::new(),
            sharing: false,
            exit_unsaved: false,
            exit_hangs: false,
            exit_takes: None,
        });
        script.cycle = true;
        script
    }
}

fn parse_pace(text: &str) -> Option<Pace> {
    let mut it = text.split_whitespace();
    match it.next()? {
        "manual" => Some(Pace::Manual),
        "instant" => Some(Pace::Instant),
        "auto" => Some(Pace::Auto(Duration::from_millis(it.next()?.parse().ok()?))),
        _ => None,
    }
}

fn unescape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars();
    while let Some(ch) = chars.next() {
        if ch != '\\' {
            out.push(ch);
            continue;
        }
        match chars.next() {
            Some('n') => out.push('\n'),
            Some('t') => out.push('\t'),
            Some('s') => out.push(' '),
            Some('\\') => out.push('\\'),
            Some(other) => {
                out.push('\\');
                out.push(other);
            }
            None => out.push('\\'),
        }
    }
    out
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Blocked {
    No,
    Input,
    Answer,
    Stuck,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FakeListing {
    NoKey,
    Refused(String),
    Held,
    Answer(Result<usize, crate::route::openrouter_listing::Failure>),
}

pub struct FakeKernel {
    pub model_choice_pending: bool,
    script: Script,
    next: usize,
    sink: KernelSink,
    pace: Pace,
    run_active: bool,
    blocked: Blocked,
    segment: Option<Segment>,
    segment_bytes: u64,
    next_segment: u32,
    tool_ids: u32,
    last_tool: Option<ToolStart>,
    steps_run: usize,
    pending_request: Option<PermissionRequest>,
    pub inputs: Vec<String>,
    pub sources: Vec<super::protections::RunSource>,
    tasks_json: Option<String>,
    pub answers: Vec<UiResponse>,
    pub submitted: Vec<(u64, String)>,
    pub shell: Vec<String>,
    pub modes: Vec<String>,
    pub rule_updates: Vec<super::PermissionRules>,
    pub agent_outputs: std::collections::HashMap<String, String>,
    pub cancelled: Vec<String>,
    pub background_shells: usize,
    pub due: Vec<String>,
    pub rebound_skills: Option<Result<String, String>>,
    pub wakeup: Result<super::Wakeup, String>,
    pub refuse_wakeup_cancel: Option<String>,
    pub cancelled_wakeups: Vec<String>,
    pub refreshes: usize,
    pub refresh_under_way: bool,
    pub offers_asked: u64,
    pub unbound_marks: Vec<String>,
    pub refreshed_offers: Option<String>,
    pub listing: FakeListing,
    pub listing_fresh: bool,
    pub listing_asks: Vec<crate::route::openrouter_listing::When>,
    pub listed_offers: Option<String>,
    pub offers: Option<String>,
    pub readiness: super::ReadinessCheck,
    pub offers_error: String,
    pub refuse_run: Option<String>,
    pub refuse_new_session: Option<String>,
    pub refuse_cancel: Option<String>,
    pub refuse_agent_output: Option<String>,
    pub refuse_mode: Option<String>,
    pub banner_alerts: Vec<String>,
    pub preset: Option<String>,
    pub config_problems: super::ConfigProblems,
    pub offer_in_use: Option<String>,
    pub selections: Vec<crate::app::model_picker::Commit>,
    pub restore_offer: Option<String>,
    pub runs_finished: usize,
    pub route_notices: Vec<String>,
    pub refuse_selection: Option<String>,
    pub unbound: Option<String>,
    pub rebinds: Vec<(String, Option<String>, Option<String>)>,
    pub route: Option<crate::route::RouteSummary>,
    pub start_model_source: Option<crate::route::start::StartModelSource>,
    pub refuse_rebind: Option<String>,
    pub refuse_adopt: Option<String>,
    next_input_id: u64,
    adopted: u64,
    pub history: Vec<super::event::SavedMessage>,
    pub calls: Vec<super::Call>,
    pub cwd_override: Option<String>,
    pub sessions_json: Option<String>,
    pub all_sessions_json: Option<String>,
    pub defer_all_sessions: bool,
    pub pending_all_sessions: Vec<(u64, super::SessionListQuery)>,
    pub switch_folder_error: Option<String>,
    pub switched_folders: Vec<(std::path::PathBuf, super::OpenTarget)>,
    pub renamed_in_folders: Vec<(Option<String>, String, String)>,
    pub saved_sessions: std::collections::HashMap<String, Vec<super::event::SavedMessage>>,
    pub saved_goals: std::collections::HashMap<String, Option<serde_json::Value>>,
    pub saved_messages: Vec<super::event::SavedMessage>,
    pub resume_id: Option<String>,
    pub resume_hint_target: Option<String>,
    pub open_resume_picker: bool,
    pub failed_start: Option<crate::app::load_failure::FailedStart>,
    pub rename_error: Option<String>,
    pub poll_events_calls: usize,
    pub pending_poll_events: std::collections::VecDeque<CoreEvent>,
    pub first_start: bool,
    pub compact_report: Option<super::CompactReport>,
    pub compact_failure: Option<String>,
    pub compact_held: bool,
    compacting: bool,
    pub compact_aborts: usize,
    pub ignored_aborts: usize,
    pub compact_finishes: usize,
    pub shell_held: bool,
    shell_running: bool,
    shell_outcome: Option<Result<String, String>>,
    pub shell_aborts: usize,
    pub shell_finishes: usize,
    pub pending_input: bool,
    pub goal: Option<serde_json::Value>,
    pub refuse_goal: Option<String>,
    pub state_root: Option<std::path::PathBuf>,
    pub json: std::collections::HashMap<super::Slot, Result<String, String>>,
    pub json_queue:
        std::collections::HashMap<super::Slot, std::collections::VecDeque<Result<String, String>>>,
    pub exports: Vec<std::path::PathBuf>,
    pub export_reply: Result<Option<String>, String>,
    pub feedback_calls: Vec<(Vec<String>, bool)>,
    pub feedback_replies: std::collections::VecDeque<Result<String, String>>,
    pub share: super::fake_share::FakeShare,
}

impl FakeKernel {
    pub fn new(script: Script, pace: Pace, sink: KernelSink) -> Self {
        let refuse_new_session = script.refuse_new_session.clone();
        let sessions_json = script.sessions.clone();
        let share = super::fake_share::FakeShare::scripted(&script);
        let saved_sessions = script
            .saved_sessions
            .iter()
            .map(|(id, text)| {
                (
                    id.clone(),
                    vec![super::event::SavedMessage {
                        role: "user".into(),
                        origin: "participant".into(),
                        blocks: vec![super::event::SavedBlock {
                            kind: "text".into(),
                            text: text.clone(),
                            ..Default::default()
                        }],
                        ..Default::default()
                    }],
                )
            })
            .collect();
        let mut kernel = Self {
            model_choice_pending: false,
            script,
            next: 0,
            sink,
            pace,
            run_active: false,
            blocked: Blocked::No,
            segment: None,
            segment_bytes: 0,
            next_segment: 0,
            tool_ids: 0,
            last_tool: None,
            steps_run: 0,
            pending_request: None,
            inputs: Vec::new(),
            sources: Vec::new(),
            tasks_json: None,
            answers: Vec::new(),
            submitted: Vec::new(),
            shell: Vec::new(),
            modes: Vec::new(),
            rule_updates: Vec::new(),
            agent_outputs: std::collections::HashMap::new(),
            cancelled: Vec::new(),
            background_shells: 0,
            due: Vec::new(),
            rebound_skills: None,
            wakeup: Ok(super::Wakeup::Absent),
            refuse_wakeup_cancel: None,
            cancelled_wakeups: Vec::new(),
            refreshes: 0,
            refresh_under_way: false,
            offers_asked: 0,
            unbound_marks: Vec::new(),
            refreshed_offers: None,
            listing: FakeListing::NoKey,
            listing_fresh: false,
            listing_asks: Vec::new(),
            listed_offers: None,
            offers: None,
            readiness: super::ReadinessCheck::Unsupported,
            offers_error: "Unsupported".to_string(),
            refuse_run: None,
            refuse_new_session,
            refuse_cancel: None,
            refuse_agent_output: None,
            refuse_mode: None,
            banner_alerts: Vec::new(),
            preset: None,
            config_problems: super::ConfigProblems::default(),
            offer_in_use: None,
            selections: Vec::new(),
            restore_offer: None,
            runs_finished: 0,
            route_notices: Vec::new(),
            refuse_selection: None,
            unbound: None,
            rebinds: Vec::new(),
            route: None,
            start_model_source: None,
            refuse_rebind: None,
            refuse_adopt: None,
            next_input_id: 1,
            adopted: 0,
            history: Vec::new(),
            calls: Vec::new(),
            cwd_override: None,
            sessions_json,
            all_sessions_json: None,
            defer_all_sessions: false,
            pending_all_sessions: Vec::new(),
            switch_folder_error: None,
            switched_folders: Vec::new(),
            renamed_in_folders: Vec::new(),
            saved_sessions,
            saved_goals: std::collections::HashMap::new(),
            saved_messages: Vec::new(),
            resume_id: None,
            resume_hint_target: None,
            open_resume_picker: false,
            failed_start: None,
            rename_error: None,
            poll_events_calls: 0,
            pending_poll_events: std::collections::VecDeque::new(),
            first_start: false,
            compact_report: None,
            compact_failure: None,
            compact_held: false,
            compacting: false,
            compact_aborts: 0,
            ignored_aborts: 0,
            compact_finishes: 0,
            shell_held: false,
            shell_running: false,
            shell_outcome: None,
            shell_aborts: 0,
            shell_finishes: 0,
            pending_input: false,
            goal: None,
            refuse_goal: None,
            state_root: None,
            json: std::collections::HashMap::new(),
            json_queue: std::collections::HashMap::new(),
            exports: Vec::new(),
            export_reply: Err("Unsupported".to_string()),
            feedback_calls: Vec::new(),
            feedback_replies: std::collections::VecDeque::new(),
            share,
        };
        if kernel.pace == Pace::Instant {
            kernel.run_until_blocked();
        }
        kernel
    }

    pub fn pace(&self) -> Pace {
        self.pace
    }

    pub fn deliver_all_sessions(&mut self) {
        let pending = std::mem::take(&mut self.pending_all_sessions);
        for (seq, query) in pending {
            if let Some(json) = &self.all_sessions_json {
                let filtered = filter_fake_sessions(json, &query);
                self.send(KernelMsg::AllSessionsListed {
                    seq,
                    listed: Ok(filtered),
                });
            }
        }
    }

    pub(super) fn send(&self, msg: KernelMsg) {
        (self.sink)(msg);
    }

    fn compact_outcome(&self) -> Option<Result<super::CompactReport, String>> {
        match (&self.compact_failure, &self.compact_report) {
            (Some(why), _) => Some(Err(why.clone())),
            (None, report) => report.clone().map(Ok),
        }
    }

    pub fn release_compact(&mut self) {
        if !std::mem::take(&mut self.compacting) {
            return;
        }
        if let Some(outcome) = self.compact_outcome() {
            self.send(KernelMsg::Compacted(outcome));
        }
    }

    pub fn release_shell(&mut self) {
        if !std::mem::take(&mut self.shell_running) {
            return;
        }
        if let Some(outcome) = self.shell_outcome.take() {
            self.send(KernelMsg::ShellDone(outcome));
        }
    }

    fn remaining(&self) -> bool {
        self.next < self.script.steps.len() || (self.script.cycle && !self.script.steps.is_empty())
    }

    fn run_until_blocked(&mut self) {
        let mut budget = 10_000;
        while budget > 0 && self.step() {
            budget -= 1;
        }
    }

    fn close_segment(&mut self, disposition: Disposition) {
        if let Some(seg) = self.segment.take() {
            self.send(KernelMsg::Event(CoreEvent::OutputSegmentEnd(SegmentEnd {
                index: seg.index,
                turn: seg.turn,
                group: seg.group,
                disposition,
                bytes: self.segment_bytes,
            })));
        }
    }

    fn open_segment(&mut self) {
        let seg = Segment {
            index: self.next_segment,
            turn: 1,
            group: self.next_segment,
        };
        self.next_segment += 1;
        self.segment = Some(seg);
        self.segment_bytes = 0;
        self.send(KernelMsg::Event(CoreEvent::OutputSegmentBegin(seg)));
    }

    fn record(&mut self, role: &str, block: super::event::SavedBlock) {
        let joins = self.history.last().is_some_and(|m| {
            m.role == role
                && (role == "assistant"
                    || (block.kind == "tool_result"
                        && m.blocks.iter().all(|b| b.kind == "tool_result")))
        });
        if joins {
            let last = self.history.last_mut().expect("last");
            if block.kind == "text"
                && let Some(prev) = last.blocks.last_mut()
                && prev.kind == "text"
            {
                prev.text.push_str(&block.text);
                return;
            }
            last.blocks.push(block);
            return;
        }
        self.history.push(super::event::SavedMessage {
            index: self.history.len(),
            role: role.to_string(),
            origin: "participant".to_string(),
            blocks: vec![block],
        });
    }

    fn record_text(&mut self, role: &str, text: &str) {
        self.record(
            role,
            super::event::SavedBlock {
                kind: "text".into(),
                text: text.to_string(),
                ..Default::default()
            },
        );
    }

    fn goal_json(&self) -> String {
        serde_json::json!({ "goal": self.goal.clone() }).to_string()
    }

    fn goal_call(&mut self, call: &super::GoalCall) -> Result<super::Reply, String> {
        use super::GoalAction;
        use super::GoalCall;
        if let Some(why) = &self.refuse_goal {
            return Err(why.clone());
        }
        match call {
            GoalCall::Get => {}
            GoalCall::Set(objective) => {
                let objective = objective.trim();
                if objective.is_empty() {
                    return Err("InvalidArgument: EmptyObjective".into());
                }
                self.goal = Some(serde_json::json!({
                    "id": "0123456789abcdef01234567",
                    "objective": objective,
                    "status": "active",
                    "token_budget": null,
                    "tokens_used": 0,
                    "time_used_ms": 0,
                }));
            }
            GoalCall::Clear => self.goal = None,
            GoalCall::Edit(_) | GoalCall::Budget(_) | GoalCall::Action(_) => {
                let Some(goal) = self.goal.as_mut() else {
                    return Err("GoalConflict: NoGoal".into());
                };
                match call {
                    GoalCall::Edit(text) => goal["objective"] = text.trim().into(),
                    GoalCall::Budget(budget) => {
                        goal["token_budget"] = match budget {
                            Some(b) if *b > 0 => (*b).into(),
                            _ => serde_json::Value::Null,
                        }
                    }
                    GoalCall::Action(action) => {
                        let status = goal["status"].as_str().unwrap_or("").to_string();
                        goal["status"] = match action {
                            GoalAction::Pause if status == "active" || status == "paused" => {
                                "paused".into()
                            }
                            GoalAction::Pause => return Err("GoalConflict: GoalNotActive".into()),
                            GoalAction::Activate => "active".into(),
                            GoalAction::Complete => "complete".into(),
                            GoalAction::Block if status == "complete" => {
                                return Err("GoalConflict: GoalComplete".into());
                            }
                            GoalAction::Block => "blocked".into(),
                        };
                    }
                    _ => {}
                }
            }
        }
        Ok(super::Reply::Json(self.goal_json()))
    }

    fn text(&mut self, text: String) {
        self.record_text("assistant", &text);
        self.segment_bytes += text.len() as u64;
        self.send(KernelMsg::Event(CoreEvent::TextChunk(text)));
    }

    fn step(&mut self) -> bool {
        if self.blocked != Blocked::No {
            return false;
        }
        if self.next >= self.script.steps.len() {
            if !self.script.cycle || self.script.steps.is_empty() {
                return false;
            }
            self.next = 0;
        }
        let step = self.script.steps[self.next].clone();
        self.next += 1;
        self.steps_run += 1;
        match step {
            Step::User(text) => self.send(KernelMsg::Script(ScriptAction::Submit(text))),
            Step::Segment(text) => {
                self.close_segment(Disposition::Commentary);
                self.open_segment();
                self.text(text);
            }
            Step::Stream(text) => {
                if self.segment.is_none() {
                    self.open_segment();
                }
                self.text(text);
            }
            Step::Think(text) => {
                self.record(
                    "assistant",
                    super::event::SavedBlock {
                        kind: "thinking".into(),
                        thinking: text.clone(),
                        ..Default::default()
                    },
                );
                self.send(KernelMsg::Event(CoreEvent::ThinkingChunk(text)))
            }
            Step::Tool { name, input } => {
                self.close_segment(Disposition::Commentary);
                self.tool_ids += 1;
                let start = ToolStart {
                    id: format!("toolu_{}", self.tool_ids),
                    name,
                    input,
                };
                self.last_tool = Some(start.clone());
                self.record(
                    "assistant",
                    super::event::SavedBlock {
                        kind: "tool_use".into(),
                        id: start.id.clone(),
                        name: start.name.clone(),
                        input: start.input.clone(),
                        ..Default::default()
                    },
                );
                self.send(KernelMsg::Event(CoreEvent::ToolStart(start)));
            }
            Step::Result { content, is_error } => {
                let tool = self.last_tool.clone().unwrap_or(ToolStart {
                    id: "toolu_0".into(),
                    name: "Tool".into(),
                    input: String::new(),
                });
                self.record(
                    "user",
                    super::event::SavedBlock {
                        kind: "tool_result".into(),
                        tool_use_id: tool.id.clone(),
                        content: content.clone(),
                        is_error,
                        ..Default::default()
                    },
                );
                self.send(KernelMsg::Event(CoreEvent::ToolResult(ToolResult {
                    id: tool.id,
                    name: tool.name,
                    input: tool.input,
                    content,
                    is_error,
                    elapsed_ms: 10,
                })));
            }
            Step::Usage { input, output } => self.send(KernelMsg::Event(CoreEvent::Usage(Usage {
                input_tokens: input,
                output_tokens: output,
                ..Usage::default()
            }))),
            Step::Permission {
                tool,
                args,
                hard,
                reason,
                server,
            } => {
                self.close_segment(Disposition::Commentary);
                let request = PermissionRequest {
                    request_id: format!("perm_{}", self.steps_run),
                    tool_call_id: format!("toolu_{}", self.tool_ids),
                    hard_to_undo: hard,
                    tool: PermissionTool {
                        namespace: if server.is_some() { "mcp" } else { "builtin" }.into(),
                        name: tool,
                        binding: String::new(),
                        server,
                    },
                    policy_generation: 1,
                    arguments_json: args,
                    responses: vec![
                        PermissionChoice::AllowOnce,
                        PermissionChoice::AllowSession,
                        PermissionChoice::DenyOnce,
                        PermissionChoice::DenySession,
                    ],
                    candidate: None,
                    reason,
                };
                self.pending_request = Some(request.clone());
                self.blocked = Blocked::Answer;
                self.send(KernelMsg::UiRequest(UiRequest::Permission(Box::new(
                    request,
                ))));
            }
            Step::Ask(questions) => {
                self.close_segment(Disposition::Commentary);
                self.blocked = Blocked::Answer;
                self.send(KernelMsg::UiRequest(UiRequest::AskQuestion(questions)));
            }
            Step::AwaitInput => {
                self.blocked = Blocked::Input;
                self.next -= 1;
                self.steps_run -= 1;
                return false;
            }
            Step::End {
                outcome,
                error,
                stop,
                turns,
                tool_calls,
            } => {
                self.close_segment(Disposition::Final);
                self.run_active = false;
                self.submitted.clear();
                self.send(KernelMsg::RunEnded(match stop {
                    Some(stop) => RunEnd::stopped(stop, turns, tool_calls),
                    None => RunEnd::new(outcome, error),
                }));
            }
            Step::Notice(text) => self.send(KernelMsg::Script(ScriptAction::Notice(text))),
            Step::SessionTitle(title) => {
                let id = "demo-session";
                self.resume_id = Some(id.to_string());
                self.sessions_json = Some(
                    serde_json::json!({
                        "project_dir": "/p",
                        "sessions": [{
                            "session_id": id,
                            "title": title,
                            "model": "fake-model",
                            "message_count": 2,
                            "last_modified_ns": 1
                        }]
                    })
                    .to_string(),
                );
            }
            Step::Adopt => {
                for (input_id, _) in std::mem::take(&mut self.submitted) {
                    self.adopted += 1;
                    self.send(KernelMsg::Event(CoreEvent::InputAdopted(InputAdopted {
                        input_id,
                        sequence: self.adopted,
                        turn: 2,
                    })));
                }
            }
            Step::Event(event) => self.send(KernelMsg::Event(event)),
            Step::PollEvent(event) => self.pending_poll_events.push_back(event),
            Step::LeanWait(on) => self.send(KernelMsg::LeanWait(on)),
            Step::Tasks(json) => {
                self.tasks_json = Some(json);
                self.send(KernelMsg::Event(CoreEvent::TasksChanged(
                    super::event::TasksChanged::Invalidated,
                )))
            }
            Step::Stderr(text) => self.send(KernelMsg::Script(ScriptAction::Stderr(text))),
            Step::Panic => self.send(KernelMsg::Script(ScriptAction::Panic)),
            Step::CallbackPanic => {
                let _ = std::thread::spawn(|| {
                    crate::term::catch_quietly(|| panic!("{CALLBACK_PANIC}"))
                })
                .join();
            }
            Step::Stuck => {
                self.blocked = Blocked::Stuck;
                return false;
            }
        }
        true
    }

    fn resume(&mut self) {
        if self.pace == Pace::Instant {
            self.run_until_blocked();
        }
    }
}

impl FakeKernel {
    pub fn is_stuck(&self) -> bool {
        self.blocked == Blocked::Stuck
    }

    fn start(&mut self, text: &str, source: super::protections::RunSource) -> Result<(), String> {
        if self.compacting {
            return Err("Busy".to_string());
        }
        if let Some(why) = &self.refuse_run {
            return Err(why.clone());
        }
        self.writable("run")?;
        self.offered_before_run();
        if self.share.on && self.resume_id.is_none() {
            self.resume_id = Some("eeee00000000000000000001".to_string());
        }
        self.inputs.push(text.to_string());
        self.sources.push(source);
        self.history.push(super::event::SavedMessage {
            index: self.history.len(),
            role: "user".into(),
            origin: "participant".into(),
            blocks: vec![super::event::SavedBlock {
                kind: "text".into(),
                text: text.to_string(),
                ..Default::default()
            }],
        });
        self.run_active = true;
        let awaiting = self.blocked == Blocked::Input
            || (self.blocked == Blocked::No
                && matches!(self.script.steps.get(self.next), Some(Step::AwaitInput)));
        if awaiting {
            self.blocked = Blocked::No;
            self.next += 1;
            self.steps_run += 1;
            self.resume();
        } else if !self.remaining() {
            self.run_active = false;
            self.submitted.clear();
            self.send(KernelMsg::RunEnded(RunEnd::new(
                RunOutcome::Completed,
                None,
            )));
        }
        Ok(())
    }
}

impl Kernel for FakeKernel {
    fn list_tasks(&mut self) -> Option<String> {
        self.tasks_json.clone()
    }

    fn resume_id(&self) -> Option<String> {
        self.resume_id.clone()
    }

    fn open_session_id(&self) -> Option<String> {
        self.own_id()
    }

    fn resume_hint_target(&mut self) -> Option<String> {
        self.resume_hint_target.clone()
    }

    fn wants_resume_picker(&self) -> bool {
        self.open_resume_picker
    }

    fn failed_start(&self) -> Option<crate::app::load_failure::FailedStart> {
        self.failed_start.clone()
    }

    fn poll_events(&mut self) -> Result<(), String> {
        self.poll_events_calls += 1;
        while let Some(ev) = self.pending_poll_events.pop_front() {
            self.send(KernelMsg::Event(ev));
        }
        Ok(())
    }

    fn saved_messages(&mut self) -> Vec<super::event::SavedMessage> {
        self.saved_messages.clone()
    }

    fn session_info(&self) -> SessionInfo {
        SessionInfo {
            version: env!("METACODES_VERSION").to_string(),
            model: "fake-model".into(),
            model_line: "fake-model · scripted kernel".into(),
            cwd: self.cwd_override.clone().unwrap_or_else(|| {
                std::env::current_dir()
                    .map(|p| p.display().to_string())
                    .unwrap_or_default()
            }),
            permission_mode: "default".into(),
            bypass_disabled: false,
            auto_disabled: false,
            unbound: self.unbound.clone(),
            started_without_metask_sign_in: false,
            first_start: self.first_start,
            model_choice_pending: self.model_choice_pending,
            notices: Vec::new(),
            banner_alerts: self.banner_alerts.clone(),
            config_problems: self.config_problems.summary(),
            preset: self.preset.clone(),
        }
    }

    fn run_input(&mut self, text: &str) -> Result<(), String> {
        self.start(text, super::protections::RunSource::Prompt)
    }

    fn run_macro(&mut self, text: &str) -> Result<(), String> {
        self.start(text, super::protections::RunSource::Macro)
    }

    fn submit_input(&mut self, text: &str) -> Result<u64, String> {
        if !self.run_active {
            return Err("InvalidState".to_string());
        }
        let id = self.next_input_id;
        self.next_input_id += 1;
        self.submitted.push((id, text.to_string()));
        Ok(id)
    }

    fn abort(&mut self) {
        if std::mem::take(&mut self.compacting) {
            self.compact_aborts += 1;
            self.send(KernelMsg::Compacted(Ok(super::CompactReport {
                outcome: super::CompactOutcome::Aborted,
                ..Default::default()
            })));
            return;
        }
        if std::mem::take(&mut self.shell_running) {
            self.shell_aborts += 1;
            self.shell_outcome = None;
            let inner = serde_json::json!({"interrupted": true}).to_string();
            let json = serde_json::json!({
                "result": inner,
                "message_position": 1,
                "interrupted": true
            })
            .to_string();
            self.send(KernelMsg::ShellDone(Ok(json)));
            return;
        }
        if self.blocked == Blocked::Stuck {
            self.ignored_aborts += 1;
            return;
        }
        if !self.run_active && self.blocked != Blocked::Answer {
            return;
        }
        self.close_segment(Disposition::Partial);
        self.blocked = Blocked::No;
        self.pending_request = None;
        self.run_active = false;
        self.submitted.clear();
        while self.next < self.script.steps.len()
            && !matches!(
                self.script.steps[self.next],
                Step::AwaitInput | Step::User(_)
            )
        {
            self.next += 1;
        }
        self.send(KernelMsg::RunEnded(RunEnd::new(RunOutcome::Aborted, None)));
        self.resume();
    }

    fn answer(&mut self, response: UiResponse) {
        self.answers.push(response);
        self.pending_request = None;
        if self.blocked == Blocked::Answer {
            self.blocked = Blocked::No;
            self.resume();
        }
    }

    fn compact_finished(&mut self) {
        self.compact_finishes += 1;
    }

    fn shell_finished(&mut self) {
        self.shell_finishes += 1;
    }

    fn set_pending_input(&mut self, pending: bool) {
        self.pending_input = pending;
    }

    fn new_session(&mut self) -> Result<(), String> {
        if self.compacting || self.shell_running {
            return Err("Busy".to_string());
        }
        if let Some(why) = &self.refuse_new_session {
            return Err(why.clone());
        }
        self.save_to_disk();
        self.history.clear();
        self.goal = None;
        self.share.save_unsaved = false;
        if self.share.on {
            self.fake_new_session();
        }
        Ok(())
    }

    fn state_root(&self) -> Option<std::path::PathBuf> {
        self.state_root.clone()
    }

    fn export_session(&mut self, dest_dir: &std::path::Path) -> Result<Option<String>, String> {
        self.exports.push(dest_dir.to_path_buf());
        self.export_reply.clone()
    }

    fn feedback(&mut self, args: &[String], wait: bool) -> Result<String, String> {
        self.feedback_calls.push((args.to_vec(), wait));
        if !wait {
            return Ok(String::new());
        }
        self.feedback_replies
            .pop_front()
            .unwrap_or_else(|| Err("Unsupported".to_string()))
    }

    fn start_all_sessions_list(&mut self, seq: u64, query: &super::SessionListQuery) {
        let Some(json) = &self.all_sessions_json else {
            return;
        };
        if self.defer_all_sessions {
            self.pending_all_sessions.push((seq, query.clone()));
            return;
        }
        let filtered = filter_fake_sessions(json, query);
        self.send(KernelMsg::AllSessionsListed {
            seq,
            listed: Ok(filtered),
        });
    }

    fn switch_folder(
        &mut self,
        folder: &std::path::Path,
        target: &super::OpenTarget,
    ) -> Result<super::SwitchOutcome, String> {
        if let Some(err) = &self.switch_folder_error {
            return Err(err.clone());
        }
        self.switched_folders
            .push((folder.to_path_buf(), target.clone()));
        self.cwd_override = Some(folder.display().to_string());
        self.resume_id = Some(target.id.clone());
        let messages = self
            .saved_sessions
            .get(&target.id)
            .cloned()
            .unwrap_or_default();
        self.history = messages.clone();
        Ok(super::SwitchOutcome {
            messages,
            deferred_target: None,
        })
    }

    fn rename_session_in(
        &mut self,
        cwd: Option<&str>,
        session_id: &str,
        custom_title: &str,
    ) -> Result<String, String> {
        self.renamed_in_folders.push((
            cwd.map(str::to_string),
            session_id.to_string(),
            custom_title.to_string(),
        ));
        if cwd.is_none() {
            return self
                .call(&super::Call::RenameSession {
                    session_id: session_id.to_string(),
                    custom_title: custom_title.to_string(),
                })
                .map(|reply| match reply {
                    super::Reply::Json(json) => json,
                    _ => String::new(),
                });
        }
        if let Some(err) = &self.rename_error {
            return Err(err.clone());
        }
        let (updated, response) =
            rename_fake_session(self.all_sessions_json.as_deref(), session_id, custom_title)?;
        self.all_sessions_json = Some(updated);
        Ok(response)
    }

    fn call(&mut self, call: &super::Call) -> Result<super::Reply, String> {
        use super::Call;
        use super::Reply;
        self.calls.push(call.clone());
        if (self.run_active || self.compacting || self.shell_running) && !call.overlaps_run() {
            return Err("Busy".into());
        }
        match call {
            Call::Conversation => Ok(Reply::Messages(self.history.clone())),
            Call::Compact => {
                self.writable("compact")?;
                let outcome = self
                    .compact_outcome()
                    .ok_or_else(|| "Unsupported".to_string())?;
                if self.compact_held {
                    self.compacting = true;
                } else {
                    self.send(KernelMsg::Compacted(outcome));
                }
                Ok(Reply::Done)
            }
            Call::Retry => {
                self.writable("retry")?;
                let Some(last) = self
                    .history
                    .iter()
                    .rposition(|m| m.role == "user" && m.blocks.iter().all(|b| b.kind == "text"))
                else {
                    return Err("InvalidState: no_user_message".into());
                };
                self.history.truncate(last + 1);
                let text = self.history[last].blocks[0].text.clone();
                self.inputs.push(text);
                self.sources.push(super::protections::RunSource::Macro);
                self.run_active = true;
                if !self.remaining() {
                    self.run_active = false;
                    self.send(KernelMsg::RunEnded(RunEnd::new(
                        RunOutcome::Completed,
                        None,
                    )));
                } else if self.blocked == Blocked::Input
                    || matches!(self.script.steps.get(self.next), Some(Step::AwaitInput))
                {
                    self.blocked = Blocked::No;
                    if matches!(self.script.steps.get(self.next), Some(Step::AwaitInput)) {
                        self.next += 1;
                        self.steps_run += 1;
                    }
                    self.resume();
                }
                Ok(Reply::Done)
            }
            Call::Rewind(position) => {
                self.writable("rewind")?;
                let index = (*position as usize).wrapping_sub(1);
                let Some(m) = self.history.get(index) else {
                    return Err("PositionOutOfRange".into());
                };
                if m.role != "user" || m.blocks.iter().any(|b| b.kind == "tool_result") {
                    return Err("NotUserMessage".into());
                }
                self.history.truncate(index);
                Ok(Reply::Done)
            }
            Call::ListSessions => self
                .sessions_json
                .clone()
                .map(Reply::Json)
                .ok_or_else(|| "Unsupported".to_string()),
            Call::ListSessionsQuery(q) => {
                let Some(json) = &self.sessions_json else {
                    return Err("Unsupported".to_string());
                };
                Ok(Reply::Json(filter_fake_sessions(json, q)))
            }
            Call::ResolveSession {
                query,
                latest,
                include_archived,
            } => {
                let Some(json) = &self.sessions_json else {
                    return Err("Unsupported".to_string());
                };
                resolve_fake_session(json, query, *latest, *include_archived).map(Reply::Json)
            }
            Call::RenameSession {
                session_id,
                custom_title,
            } => {
                if let Some(err) = &self.rename_error {
                    return Err(err.clone());
                }
                if self.run_active && self.resume_id.as_deref() == Some(session_id.as_str()) {
                    return Err("Busy: Session has an active run".into());
                }
                if custom_title.len() > 256 || custom_title.chars().any(char::is_control) {
                    return Err(
                        "InvalidArgument: custom_title must be valid UTF-8 within 256 bytes without control characters"
                            .into(),
                    );
                }
                let updated =
                    rename_fake_session(self.sessions_json.as_deref(), session_id, custom_title)?;
                self.sessions_json = Some(updated.0);
                Ok(Reply::Json(updated.1))
            }
            Call::Resume(id) => match self.saved_sessions.get(id) {
                Some(messages) => {
                    self.history = messages.clone();
                    self.resume_id = Some(id.clone());
                    self.share.save_unsaved = false;
                    if let Some(goal) = self.saved_goals.get(id) {
                        self.goal = goal.clone();
                    }
                    Ok(Reply::Messages(messages.clone()))
                }
                None => Err("InvalidArgument: session_not_found".into()),
            },
            Call::Goal(goal) => {
                if self.goal_withheld() {
                    return Err(super::fake_share::GOAL_WITHHELD.into());
                }
                if *goal != super::GoalCall::Get {
                    self.writable("goal")?;
                }
                let reply = self.goal_call(goal)?;
                if *goal != super::GoalCall::Get
                    && let Err(why) = self.save_goal_change()
                {
                    let json = self.goal_json();
                    return Ok(super::Reply::GoalUnsaved { json, why });
                }
                Ok(reply)
            }
            Call::Json(slot, _) if self.json_queue.get(slot).is_some_and(|q| !q.is_empty()) => {
                let reply = self
                    .json_queue
                    .get_mut(slot)
                    .and_then(|q| q.pop_front())
                    .expect("queued reply");
                if *slot == super::Slot::SetReasoningEffort
                    && let Ok(out) = &reply
                    && let Some(route) = self.route.as_mut()
                    && let Ok(value) = serde_json::from_str::<serde_json::Value>(out)
                {
                    route.effort = value["reasoning_effort"]
                        .as_str()
                        .filter(|s| !s.is_empty())
                        .map(str::to_string);
                }
                reply.map(Reply::Json)
            }
            Call::Json(slot, _) => match self.json.get(slot).cloned() {
                Some(Ok(json)) => {
                    if *slot == super::Slot::SetReasoningEffort
                        && let Some(route) = self.route.as_mut()
                        && let Ok(value) = serde_json::from_str::<serde_json::Value>(&json)
                    {
                        route.effort = value["reasoning_effort"]
                            .as_str()
                            .filter(|s| !s.is_empty())
                            .map(str::to_string);
                    }
                    Ok(Reply::Json(json))
                }
                Some(Err(err)) => Err(err),
                None => Err("Unsupported".into()),
            },
            Call::RunSkill(run) => self
                .start(
                    &format!("<skill {}>", run.skill_id),
                    super::protections::RunSource::Skill,
                )
                .map(|()| Reply::Done),
            Call::TeamworkInterview(_) => {
                if let Some(result) = self.json.get(&super::Slot::TeamworkInterview) {
                    self.send(KernelMsg::TeamworkInterviewed(result.clone()));
                }
                Ok(Reply::Done)
            }
            Call::GoalContinue => {
                if self.goal.as_ref().and_then(|g| g["status"].as_str()) != Some("active") {
                    return Err("GoalConflict: GoalNotActive".into());
                }
                self.start("<goal continuation>", super::protections::RunSource::Macro)
                    .map(|()| Reply::Done)
            }
        }
    }

    fn agent_output(&mut self, id: &str) -> Result<String, String> {
        if let Some(why) = &self.refuse_agent_output {
            return Err(why.clone());
        }
        Ok(self.agent_outputs.get(id).cloned().unwrap_or_default())
    }

    fn mark_unbound(&mut self, why: &str) {
        self.unbound_marks.push(why.to_string());
    }

    fn sharing(&self) -> bool {
        self.share.on
    }

    fn startup_target(&self) -> Option<super::OpenTarget> {
        self.share.startup_target.clone()
    }

    fn probe_sessions(&mut self, ids: &[String]) -> Result<Vec<super::share::Probe>, String> {
        self.fake_probe(ids)
    }

    fn request_handoff(&mut self, session_id: &str) -> super::share::HandoffAnswer {
        self.fake_request(session_id)
    }

    fn cancel_handoff(
        &mut self,
        session_id: &str,
        request: &super::share::RequestId,
    ) -> Result<(), String> {
        self.fake_cancel(session_id, request);
        Ok(())
    }

    fn poll_handoff(
        &mut self,
        host_wakeups: u32,
    ) -> Result<Option<super::share::SeenRequest>, String> {
        Ok(self.fake_poll(host_wakeups))
    }

    fn decline_handoff(
        &mut self,
        request: &super::share::RequestId,
        reason: super::share::HostReason,
    ) -> Result<(), String> {
        self.fake_decline(request, reason);
        Ok(())
    }

    fn abort_yield(&mut self) -> Result<(), String> {
        self.fake_abort_yield();
        Ok(())
    }

    fn start_job(
        &mut self,
        id: super::share::JobId,
        job: &super::share::Job,
    ) -> Result<(), String> {
        self.fake_start(id, job);
        Ok(())
    }

    fn fork_progress(&mut self, _job: super::share::JobId) -> Option<super::share::ForkProgress> {
        self.share.fork_progress
    }

    fn adopt_opened(&mut self, job: super::share::JobId) -> Result<(), String> {
        self.fake_adopt(job)
    }

    fn discard_opened(&mut self, job: super::share::JobId) {
        self.fake_discard(job);
    }

    fn release_session(&mut self, view: &str) -> Result<(), String> {
        self.fake_release(view)
    }

    fn settle_for_exit(
        &mut self,
        clock: &super::share_steps::ExitClock,
        stop: &mut dyn FnMut(Duration) -> bool,
    ) -> super::share::Exit {
        self.fake_exit(clock, stop)
    }

    fn save_unsaved(&self) -> bool {
        self.share.save_unsaved
    }

    fn wind_down(
        &mut self,
        clock: &super::share_steps::ExitClock,
        stop: &mut dyn FnMut(Duration) -> bool,
    ) -> bool {
        if self.blocked != Blocked::Stuck {
            return true;
        }
        loop {
            let left = clock.left();
            if left.is_zero() || stop(left.min(WIND_DOWN_CHECK)) {
                return false;
            }
        }
    }

    fn goal_anchor(&mut self) -> Option<super::share::ContentId> {
        self.share.anchor.clone()
    }

    fn store_goal_anchor(&mut self, content_id: Option<&super::share::ContentId>) {
        self.fake_store_anchor(content_id);
    }

    fn take_rebound_skills(&mut self) -> Option<Result<String, String>> {
        self.rebound_skills.take()
    }

    fn take_due(&mut self) -> Result<Vec<String>, String> {
        self.writable("take_due")?;
        if self.due.is_empty() {
            return Ok(Vec::new());
        }
        Ok(vec![self.due.remove(0)])
    }

    fn pending_wakeup(&mut self) -> Result<super::Wakeup, String> {
        if self.run_active {
            return Ok(super::Wakeup::Unlisted);
        }
        self.wakeup.clone()
    }

    fn cancel_wakeup(&mut self, wakeup: &super::ScheduledWakeup) -> Result<(), String> {
        if self.run_active {
            return Err("Busy".to_string());
        }
        if let Some(why) = &self.refuse_wakeup_cancel {
            return Err(why.clone());
        }
        self.cancelled_wakeups.push(wakeup.id.clone());
        self.wakeup = Ok(super::Wakeup::Absent);
        Ok(())
    }

    fn kill_background_jobs(&mut self) -> Result<usize, String> {
        Ok(std::mem::take(&mut self.background_shells))
    }

    fn refresh_openrouter(
        &mut self,
        when: crate::route::openrouter_listing::When,
    ) -> Result<bool, String> {
        self.listing_asks.push(when);
        if when == crate::route::openrouter_listing::When::MissingOrStale && self.listing_fresh {
            return Ok(false);
        }
        match self.listing.clone() {
            FakeListing::NoKey => Ok(false),
            FakeListing::Refused(why) => Err(why),
            FakeListing::Held => Ok(true),
            FakeListing::Answer(result) => {
                if result.is_ok()
                    && let Some(json) = &self.listed_offers
                {
                    self.offers = Some(json.clone());
                }
                self.send(KernelMsg::OpenRouterListed(result));
                Ok(true)
            }
        }
    }

    fn refresh_offers(&mut self) -> Result<super::OffersAsk, String> {
        self.refreshes += 1;
        if self.refresh_under_way && self.offers_asked > 0 {
            return Ok(super::OffersAsk(self.offers_asked));
        }
        self.offers_asked += 1;
        let ask = super::OffersAsk(self.offers_asked);
        let listed = match (
            &self.refreshed_offers,
            self.json.get(&super::Slot::Offers),
            &self.offers,
        ) {
            (Some(json), _, _) => Ok(json.clone()),
            (None, Some(result), _) => result.clone(),
            (None, None, Some(json)) => Ok(json.clone()),
            (None, None, None) => Err(self.offers_error.clone()),
        };
        if let (Some(json), Ok(_)) = (&self.refreshed_offers, &listed) {
            self.offers = Some(json.clone());
        }
        self.send(KernelMsg::OffersRefreshed { ask, listed });
        Ok(ask)
    }

    fn cancel_agent(&mut self, id: &str) -> Result<(), String> {
        if let Some(why) = &self.refuse_cancel {
            return Err(why.clone());
        }
        self.cancelled.push(id.to_string());
        Ok(())
    }

    fn model_offers(&mut self) -> Result<String, String> {
        self.offers.clone().ok_or_else(|| self.offers_error.clone())
    }

    fn readiness(&mut self) -> super::ReadinessCheck {
        self.readiness.clone()
    }

    fn current_offer(&self) -> Option<String> {
        self.offer_in_use.clone()
    }

    fn route_summary(&self) -> Option<crate::route::RouteSummary> {
        self.route.clone()
    }

    fn start_model_source(&self) -> Option<crate::route::start::StartModelSource> {
        self.start_model_source.clone()
    }

    fn select_offer(&mut self, commit: &crate::app::model_picker::Commit) -> Result<(), String> {
        if self.compacting {
            return Err("Busy".to_string());
        }
        if let Some(why) = &self.refuse_selection {
            return Err(why.clone());
        }
        self.writable("select_offer")?;
        self.selections.push(commit.clone());
        self.offer_in_use = Some(commit.offer_id.clone());
        if let Some(route) = self.route.as_mut() {
            route.offer_id = Some(commit.offer_id.clone());
            route.effort = commit
                .controls
                .iter()
                .find(|(id, _)| id == "reasoning_effort")
                .map(|(_, v)| v.clone());
            if let Some(offers_json) = &self.offers
                && let Some(offer) = crate::app::model_picker::parse_offers(offers_json)
                    .into_iter()
                    .find(|o| o.offer_id == commit.offer_id)
            {
                route.provider = offer.provider;
                route.model = offer.model;
                route.channel = offer.channel;
            }
        }
        self.unbound = None;
        self.preset = None;
        Ok(())
    }

    fn take_notices(&mut self) -> Vec<String> {
        std::mem::take(&mut self.route_notices)
    }

    fn run_finished(&mut self) -> bool {
        self.runs_finished += 1;
        match self.restore_offer.take() {
            Some(offer_id) => {
                self.offer_in_use = Some(offer_id.clone());
                if let Some(route) = self.route.as_mut() {
                    route.offer_id = Some(offer_id.clone());
                    if let Some(offers_json) = &self.offers
                        && let Some(offer) = crate::app::model_picker::parse_offers(offers_json)
                            .into_iter()
                            .find(|o| o.offer_id == offer_id)
                    {
                        route.provider = offer.provider;
                        route.model = offer.model;
                        route.channel = offer.channel;
                    }
                }
                true
            }
            None => false,
        }
    }

    fn adopt_login(&mut self, _provider: &str) -> Result<bool, String> {
        match &self.refuse_adopt {
            Some(why) => Err(why.clone()),
            None => Ok(false),
        }
    }

    fn rebind(
        &mut self,
        provider: &str,
        model: Option<&str>,
        effort: Option<&str>,
    ) -> Result<(), String> {
        if let Some(why) = &self.refuse_rebind {
            return Err(why.clone());
        }
        self.rebinds.push((
            provider.to_string(),
            model.map(str::to_string),
            effort.map(str::to_string),
        ));
        if let Some(route) = self.route.as_mut() {
            route.provider = provider.to_string();
            if let Some(model) = model {
                route.model = model.to_string();
            }
            route.effort = effort.map(str::to_string);
            if let Some(offers_json) = &self.offers
                && let Some(offer) = crate::app::model_picker::parse_offers(offers_json)
                    .into_iter()
                    .find(|o| o.provider == route.provider && o.model == route.model)
            {
                route.offer_id = Some(offer.offer_id.clone());
                route.channel = offer.channel;
                self.offer_in_use = Some(offer.offer_id);
            }
        }
        self.unbound = None;
        self.preset = None;
        Ok(())
    }

    fn update_permission_rules(&mut self, rules: &super::PermissionRules) -> Result<(), String> {
        if self.run_active || self.compacting || self.shell_running {
            return Err("Busy".to_string());
        }
        self.rule_updates.push(rules.clone());
        Ok(())
    }

    fn set_permission_mode(&mut self, mode: &str) -> Result<(), String> {
        if let Some(why) = &self.refuse_mode {
            return Err(why.clone());
        }
        self.writable("mode")?;
        self.modes.push(mode.to_string());
        Ok(())
    }

    fn run_shell(&mut self, command: &str) -> Result<String, String> {
        self.writable("shell")?;
        self.shell.push(command.to_string());
        if command == "false" {
            return Err("ShellFailed".to_string());
        }
        let stdout = if command == "true" {
            String::new()
        } else {
            format!("ran {command}\n")
        };
        let inner = serde_json::json!({"stdout": stdout, "stderr": "", "exit_code": 0}).to_string();
        Ok(serde_json::json!({"result": inner, "message_position": 1}).to_string())
    }

    fn start_shell(&mut self, command: &str) -> Result<(), String> {
        if self.run_active || self.compacting || self.shell_running {
            return Err("Busy".to_string());
        }
        let outcome = self.run_shell(command);
        if self.shell_held {
            self.shell_running = true;
            self.shell_outcome = Some(outcome);
        } else {
            self.send(KernelMsg::ShellDone(outcome));
        }
        Ok(())
    }

    fn debug_advance(&mut self) -> bool {
        self.step()
    }

    fn debug_steps(&self) -> usize {
        self.steps_run
    }
}

fn fake_effective_source(value: &serde_json::Value) -> &str {
    let raw = value["creator_product"]
        .as_str()
        .filter(|s| !s.is_empty())
        .or_else(|| value["writer_product"].as_str().filter(|s| !s.is_empty()))
        .unwrap_or("");
    if raw == "metawork" {
        "metawork"
    } else if raw.is_empty() || raw == "metacodes" || raw == "metacodes-agentcore" {
        "metacodes"
    } else {
        raw
    }
}

fn fake_entry_label(value: &serde_json::Value) -> &str {
    value["display_label"]
        .as_str()
        .filter(|s| !s.is_empty())
        .or_else(|| value["title"].as_str())
        .unwrap_or("")
}

fn filter_fake_sessions(json: &str, q: &super::SessionListQuery) -> String {
    let Ok(mut root) = serde_json::from_str::<serde_json::Value>(json) else {
        return json.to_string();
    };
    let Some(items) = root["sessions"].as_array().cloned() else {
        return json.to_string();
    };
    let trimmed = q.query.trim();
    let needle = trimmed.to_ascii_lowercase();
    let mut filtered: Vec<serde_json::Value> = items
        .into_iter()
        .filter(|item| {
            if !q.include_archived && item["archived"].as_bool() == Some(true) {
                return false;
            }
            if q.source != "all" && !q.source.is_empty() && fake_effective_source(item) != q.source
            {
                return false;
            }
            if needle.is_empty() {
                return true;
            }
            let sid = item["session_id"].as_str().unwrap_or("");
            if sid.len() == 24 && sid == trimmed {
                return true;
            }
            let label = fake_entry_label(item).to_ascii_lowercase();
            let title = item["title"].as_str().unwrap_or("").to_ascii_lowercase();
            label.contains(&needle) || title.contains(&needle)
        })
        .collect();
    if q.sort == "created_desc" {
        filtered.sort_by(|a, b| {
            let ca = a["created_at_ms"].as_i64().unwrap_or(0);
            let cb = b["created_at_ms"].as_i64().unwrap_or(0);
            cb.cmp(&ca).then_with(|| {
                let ma = a["last_modified_ns"].as_i64().unwrap_or(0);
                let mb = b["last_modified_ns"].as_i64().unwrap_or(0);
                mb.cmp(&ma)
            })
        });
    } else {
        filtered.sort_by(|a, b| {
            let ma = a["last_modified_ns"].as_i64().unwrap_or(0);
            let mb = b["last_modified_ns"].as_i64().unwrap_or(0);
            mb.cmp(&ma)
        });
    }
    root["sessions"] = serde_json::Value::Array(filtered);
    root.to_string()
}

fn resolve_fake_session(
    json: &str,
    query: &str,
    latest: bool,
    include_archived: bool,
) -> Result<String, String> {
    let root: serde_json::Value = serde_json::from_str(json).map_err(|e| e.to_string())?;
    let items: Vec<serde_json::Value> = root["sessions"]
        .as_array()
        .cloned()
        .unwrap_or_default()
        .into_iter()
        .filter(|item| include_archived || item["archived"].as_bool() != Some(true))
        .collect();
    if latest {
        return items
            .into_iter()
            .next()
            .map(|v| v.to_string())
            .ok_or_else(|| {
                "InvalidArgument: error: --resume: no saved sessions in this directory.".into()
            });
    }
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return Err("InvalidArgument: error: --resume: query must not be empty".into());
    }
    if trimmed.len() == 24
        && trimmed
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        && let Some(found) = items
            .iter()
            .find(|item| item["session_id"].as_str() == Some(trimmed))
    {
        return Ok(found.to_string());
    }
    let matches: Vec<&serde_json::Value> = items
        .iter()
        .filter(|item| {
            fake_entry_label(item).eq_ignore_ascii_case(trimmed)
                || item["title"]
                    .as_str()
                    .unwrap_or("")
                    .eq_ignore_ascii_case(trimmed)
        })
        .collect();
    match matches.as_slice() {
        [only] => Ok(only.to_string()),
        [] => Err(format!(
            "InvalidArgument: error: --resume: no session matching '{trimmed}' ({} sessions in this directory). Run --resume in a terminal to pick one.",
            items.len()
        )),
        many => {
            let mut lines = vec![format!(
                "InvalidArgument: error: --resume: {} sessions match '{trimmed}':",
                many.len()
            )];
            for m in many {
                lines.push(format!("  {}", fake_entry_label(m)));
            }
            Err(lines.join("\n"))
        }
    }
}

fn rename_fake_session(
    json: Option<&str>,
    session_id: &str,
    custom_title: &str,
) -> Result<(String, String), String> {
    let Some(json) = json else {
        return Err("Unsupported".into());
    };
    let mut root: serde_json::Value = serde_json::from_str(json).map_err(|e| e.to_string())?;
    let Some(items) = root["sessions"].as_array_mut() else {
        return Err("InvalidArgument: session_not_found".into());
    };
    let Some(entry) = items
        .iter_mut()
        .find(|item| item["session_id"].as_str() == Some(session_id))
    else {
        return Err("InvalidArgument: session_not_found".into());
    };
    let auto_title = entry["auto_title"].as_str().unwrap_or("").to_string();
    let title_guess = entry["title_guess"]
        .as_str()
        .filter(|s| !s.is_empty())
        .or_else(|| entry["title"].as_str())
        .unwrap_or("")
        .to_string();
    let (effective, source) = if !custom_title.is_empty() {
        (custom_title.to_string(), "user")
    } else if !auto_title.is_empty() {
        (auto_title.clone(), "auto")
    } else {
        (title_guess.clone(), "guess")
    };
    entry["custom_title"] = serde_json::Value::String(custom_title.to_string());
    entry["title"] = serde_json::Value::String(effective.clone());
    entry["display_label"] = serde_json::Value::String(effective.clone());
    entry["title_source"] = serde_json::Value::String(source.to_string());
    let response = serde_json::json!({
        "session_id": session_id,
        "title": effective,
        "custom_title": custom_title,
        "auto_title": auto_title,
        "title_source": source,
        "display_label": effective,
    })
    .to_string();
    Ok((root.to_string(), response))
}

const BUILTIN: &str = r"# built-in demo, one step per tick
user 给我讲讲这个仓库的终端界面是怎么画的
think 先看看界面分几块。
assistant 终端界面分成三块：
stream 上面是对话区，下面是多行输入框，
stream 最下面一行是提示行。\n对话区会跟着新内容往下走；
stream 你按 PgUp 翻上去以后，它就停在你看的那一行，
stream 新内容继续在后面追加，不会把你带跑。
tool Read {\x22file_path\x22:\x22src/view/mod.rs\x22}
result fn render()\nfn layout()\nfn render_footer()
assistant Mixed 中英混排 line: the renderer wraps 中文 by display width, keeps URLs like https://example.com/a/very/long/path/that/should/not/break intact, and treats 全角标点，句号。as wide glyphs while English words stay whole.
code fn main() {\n    println!(\x22你好, world\x22);\n    let v: Vec<u32> = (0..10).collect();\n}
table ┌────────┬──────────┬────────┐\n│ 名字   │ 状态     │ 用时   │\n├────────┼──────────┼────────┤\n│ build  │ 通过 ✅  │ 12.3s  │\n│ test   │ 失败 ❌  │ 4.0s   │\n└────────┴──────────┴────────┘
assistant 表情行：👨‍👩‍👧‍👦 家庭 · 🏳️‍🌈 彩虹旗 · 🇨🇳 🇺🇸 🇯🇵 国旗 · 👍🏽 肤色 · 🧑‍💻 程序员
usage 1200 340
end
notice (demo) streaming continues…
";
