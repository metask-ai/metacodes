use std::collections::HashSet;
use std::path::Path;
use std::path::PathBuf;

use serde::Deserialize;

use super::Effect;
use super::Event;
use super::UiState;
use crate::commands;
use crate::kernel::Kernel;
use crate::kernel::event::ModelError;
use crate::transcript::CellKind;

pub const PROMPT_ENV: &str = "METACODES_FEEDBACK_PROMPT";
pub const ORIGIN_ENV: &str = "METACODES_FEEDBACK_URL";
pub const DEFAULT_ORIGIN: &str = "https://support.metask-ai.com";
const MAX_ERROR_REPORTS: usize = 16;
const DRAFTS: [&str; 2] = ["feedback", "drafts"];

pub const ASK_SUGGESTION: &str =
    "What would you like to tell us? Type it and press Enter (/cancel to stop).";
pub const ASK_BUG: &str = "Describe the bug: what you did, what you expected and what happened instead (/cancel to stop).";
pub const ASK_ATTACH: &str = "Attach this session (its transcript, metadata and request spans) so we can reproduce it? [y/N]";
pub const ASK_ERROR_SESSION: &str = "Send this session to the metacodes team to help improve the product? You see the files before anything is uploaded. [y/N]";
pub const ASK_UPLOAD: &str = "Upload them? [y/N]";
pub const ASK_EXPORT: &str = "Save the report as a zip file you can send us another way? [y/N]";
pub const HINT_BUG: &str = "To report this with the session attached, use /bug.";
pub const CANCELLED: &str = "Feedback cancelled; nothing was sent.";
pub const CANCELLED_ESC: &str = "Feedback cancelled.";
pub const INVALID_ANSWER: &str = "Please answer y or n (Esc or /cancel stops).";
pub const NOT_SENT: &str = "Not sent.";
pub const SENDING: &str = "Sending…";
pub const NOTHING_SAVED: &str =
    "This session has nothing saved yet; sending the report without it.";
pub const NOTHING_SAVED_ERROR: &str = "This session has nothing saved yet; nothing more was sent.";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Suggestion,
    Bug,
    Error,
}

impl Kind {
    pub fn wire(self) -> &'static str {
        match self {
            Kind::Suggestion => "suggestion",
            Kind::Bug => "bug",
            Kind::Error => "error",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Step {
    Describe,
    Attach,
    Staging,
    Confirm,
    Sending,
    Export,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Staged {
    pub dir: PathBuf,
    pub session_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Flow {
    pub id: u64,
    pub kind: Kind,
    pub step: Step,
    pub description: String,
    pub diagnostics: Option<String>,
    pub staged: Option<Staged>,
    pub key: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Feedback {
    pub flow: Option<Flow>,
    pub prompt: bool,
    pub prompted: bool,
    pub reported: HashSet<String>,
    pub next_flow: u64,
}

impl Default for Feedback {
    fn default() -> Self {
        Self {
            flow: None,
            prompt: true,
            prompted: false,
            reported: HashSet::new(),
            next_flow: 0,
        }
    }
}

impl Feedback {
    pub fn from_env() -> Self {
        Self {
            prompt: switched_on(std::env::var(PROMPT_ENV).ok().as_deref()),
            ..Self::default()
        }
    }
}

pub fn switched_on(value: Option<&str>) -> bool {
    !value.is_some_and(|v| {
        ["off", "0", "false", "no"]
            .iter()
            .any(|off| v.trim().eq_ignore_ascii_case(off))
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Report {
    pub kind: Kind,
    pub description: String,
    pub diagnostics: Option<String>,
    pub attached: Option<Staged>,
    pub key: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Labels {
    pub model: Option<String>,
    pub provider: Option<String>,
}

impl Report {
    pub fn args(&self, verb: &str, labels: &Labels) -> Vec<String> {
        let mut args = vec![
            "feedback".to_string(),
            verb.to_string(),
            "--kind".to_string(),
            self.kind.wire().to_string(),
        ];
        let mut push = |flag: &str, value: &str| {
            args.push(flag.to_string());
            args.push(value.to_string());
        };
        if !self.description.is_empty() {
            push("--description", &self.description);
        }
        if let Some(model) = labels.model.as_deref().filter(|m| !m.is_empty()) {
            push("--model", model);
        }
        if let Some(provider) = labels.provider.as_deref().filter(|p| !p.is_empty()) {
            push("--provider", provider);
        }
        if let Some(diagnostics) = &self.diagnostics {
            push("--diagnostics", diagnostics);
        }
        if let Some(staged) = &self.attached {
            push("--session-id", &staged.session_id);
            push("--files", &staged.dir.display().to_string());
        }
        if let Some(key) = &self.key {
            push("--key", key);
        }
        args
    }
}

pub fn automatic_args(diagnostics: &str, labels: &Labels) -> Vec<String> {
    let mut args = vec![
        "feedback".to_string(),
        "send".to_string(),
        "--automatic".to_string(),
        "--diagnostics".to_string(),
        diagnostics.to_string(),
    ];
    if let Some(model) = labels.model.as_deref().filter(|m| !m.is_empty()) {
        args.extend(["--model".to_string(), model.to_string()]);
    }
    if let Some(provider) = labels.provider.as_deref().filter(|p| !p.is_empty()) {
        args.extend(["--provider".to_string(), provider.to_string()]);
    }
    args
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Job {
    Stage(u64),
    Send(Report),
    Export(Report),
    Automatic(String),
    Discard(PathBuf),
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct PreviewFile {
    pub name: String,
    pub bytes: u64,
    #[serde(default)]
    pub masked_lines: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Preview {
    pub staged: Staged,
    pub files: Vec<PreviewFile>,
    pub total_bytes: u64,
    pub origin: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct Outcome {
    #[serde(default)]
    pub key: Option<String>,
    pub outcome: String,
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default)]
    pub status: Option<u16>,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Done {
    Staged(u64, Result<Option<Preview>, String>),
    Sent(Result<Outcome, String>),
    Exported(Result<String, String>),
}

pub fn perform<K: Kernel + ?Sized>(kernel: &mut K, job: Job) -> Option<Event> {
    let labels = labels_of(kernel);
    match job {
        Job::Stage(id) => Some(Event::Feedback(Done::Staged(id, stage(kernel)))),
        Job::Send(report) => {
            let sent = kernel
                .feedback(&report.args("send", &labels), true)
                .and_then(|out| last_json::<Outcome>(&out));
            Some(Event::Feedback(Done::Sent(sent)))
        }
        Job::Export(report) => {
            #[derive(Deserialize)]
            struct Saved {
                path: String,
            }
            let saved = kernel
                .feedback(&report.args("export", &labels), true)
                .and_then(|out| last_json::<Saved>(&out))
                .map(|s| s.path);
            Some(Event::Feedback(Done::Exported(saved)))
        }
        Job::Automatic(diagnostics) => {
            let _ = kernel.feedback(&automatic_args(&diagnostics, &labels), false);
            None
        }
        Job::Discard(dir) => {
            let _ = std::fs::remove_dir_all(dir);
            None
        }
    }
}

fn labels_of<K: Kernel + ?Sized>(kernel: &K) -> Labels {
    match kernel.route_summary() {
        Some(route) => Labels {
            model: Some(route.model),
            provider: Some(route.provider_name),
        },
        None => Labels {
            model: Some(kernel.session_info().model).filter(|m| !m.is_empty()),
            provider: None,
        },
    }
}

fn last_json<T: for<'a> Deserialize<'a>>(out: &str) -> Result<T, String> {
    out.lines()
        .rev()
        .find_map(|line| serde_json::from_str::<T>(line.trim()).ok())
        .ok_or_else(|| format!("unexpected answer from metacodes feedback: {}", out.trim()))
}

fn stage<K: Kernel + ?Sized>(kernel: &mut K) -> Result<Option<Preview>, String> {
    let dir = draft_dir(kernel.state_root().as_deref())?;
    let exported = match kernel.export_session(&dir) {
        Ok(Some(json)) => json,
        Ok(None) => {
            let _ = std::fs::remove_dir_all(&dir);
            return Ok(None);
        }
        Err(err) => {
            let _ = std::fs::remove_dir_all(&dir);
            return Err(err);
        }
    };
    #[derive(Deserialize)]
    struct Exported {
        session_id: String,
        #[serde(default)]
        total_bytes: u64,
        #[serde(default)]
        files: Vec<PreviewFile>,
    }
    let parsed: Exported = serde_json::from_str(&exported).map_err(|e| {
        let _ = std::fs::remove_dir_all(&dir);
        e.to_string()
    })?;
    if parsed.files.is_empty() {
        let _ = std::fs::remove_dir_all(&dir);
        return Ok(None);
    }
    Ok(Some(Preview {
        staged: Staged {
            dir,
            session_id: parsed.session_id,
        },
        files: parsed.files,
        total_bytes: parsed.total_bytes,
        origin: origin(std::env::var(ORIGIN_ENV).ok().as_deref()),
    }))
}

pub fn origin(named: Option<&str>) -> String {
    match named.map(|o| o.trim().trim_end_matches('/')) {
        Some(o) if !o.is_empty() => o.to_string(),
        _ => DEFAULT_ORIGIN.to_string(),
    }
}

fn draft_dir(state_root: Option<&Path>) -> Result<PathBuf, String> {
    let base = match state_root {
        Some(root) => DRAFTS
            .iter()
            .fold(root.to_path_buf(), |p, part| p.join(part)),
        None => std::env::temp_dir().join("metacodes-feedback"),
    };
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or_default();
    let dir = base.join(format!("{}-{stamp}", std::process::id()));
    std::fs::create_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    Ok(dir)
}

fn say(state: &mut UiState, kind: CellKind, text: &str) {
    state.transcript.push(kind, text);
    state.transcript.scroll_to_bottom();
}

fn discard(flow: &Flow) -> Vec<Effect> {
    match &flow.staged {
        Some(staged) => vec![Effect::Feedback(Job::Discard(staged.dir.clone()))],
        None => Vec::new(),
    }
}

fn close(state: &mut UiState) -> Vec<Effect> {
    match state.feedback.flow.take() {
        Some(flow) => discard(&flow),
        None => Vec::new(),
    }
}

pub fn active(state: &UiState) -> bool {
    state.feedback.flow.is_some()
}

pub fn start(state: &mut UiState, kind: Kind, text: &str) -> Vec<Effect> {
    let mut fx = close(state);
    let id = next_id(state);
    state.feedback.flow = Some(Flow {
        id,
        kind,
        step: Step::Describe,
        description: String::new(),
        diagnostics: None,
        staged: None,
        key: None,
    });
    let text = text.trim();
    if text.is_empty() {
        let ask = if kind == Kind::Bug {
            ASK_BUG
        } else {
            ASK_SUGGESTION
        };
        say(state, CellKind::CommandResult, ask);
    } else {
        describe(state, text);
    }
    fx.push(Effect::Redraw);
    fx
}

fn describe(state: &mut UiState, text: &str) {
    if let Some(flow) = state.feedback.flow.as_mut() {
        flow.description = text.to_string();
        flow.step = Step::Attach;
    }
    say(state, CellKind::CommandResult, ASK_ATTACH);
}

fn yes(line: &str) -> bool {
    let answer = line.trim();
    answer.eq_ignore_ascii_case("y") || answer.eq_ignore_ascii_case("yes")
}

fn no(line: &str) -> bool {
    let answer = line.trim();
    answer.is_empty() || answer.eq_ignore_ascii_case("n") || answer.eq_ignore_ascii_case("no")
}

pub enum Answered {
    Taken(Vec<Effect>),
    PassOn(Vec<Effect>),
}

fn waiting(step: Step) -> bool {
    matches!(
        step,
        Step::Describe | Step::Staging | Step::Attach | Step::Confirm | Step::Export
    )
}

fn next_id(state: &mut UiState) -> u64 {
    state.feedback.next_flow += 1;
    state.feedback.next_flow
}

fn names_command(state: &UiState, line: &str) -> bool {
    let Some(slash) = commands::slash(line) else {
        return false;
    };
    commands::find(slash.name).is_some()
        || state
            .skill_catalog
            .as_ref()
            .and_then(|catalog| catalog.find(slash.name))
            .is_some_and(|skill| skill.user_invocable)
}

fn reask(state: &mut UiState, question: &str) -> Vec<Effect> {
    say(state, CellKind::ResultWarn, INVALID_ANSWER);
    say(state, CellKind::CommandResult, question);
    Vec::new()
}

pub fn asks_by_itself(state: &UiState) -> bool {
    state
        .feedback
        .flow
        .as_ref()
        .is_some_and(|f| f.kind == Kind::Error && f.step == Step::Attach)
}

pub fn awaiting_yes_or_no(state: &UiState) -> bool {
    state
        .feedback
        .flow
        .as_ref()
        .is_some_and(|f| matches!(f.step, Step::Attach | Step::Confirm | Step::Export))
}

pub fn cancel_by_key(state: &mut UiState) -> Option<Vec<Effect>> {
    let flow = state.feedback.flow.as_ref()?;
    if flow.step == Step::Sending {
        return None;
    }
    let mut fx = close(state);
    say(state, CellKind::ResultDim, CANCELLED_ESC);
    fx.push(Effect::Redraw);
    Some(fx)
}

pub fn answer(state: &mut UiState, line: &str) -> Answered {
    let Some(flow) = state.feedback.flow.clone() else {
        return Answered::PassOn(Vec::new());
    };
    if line.trim() == "/cancel" {
        let mut fx = close(state);
        say(state, CellKind::ResultDim, CANCELLED);
        fx.push(Effect::Redraw);
        return Answered::Taken(fx);
    }
    if waiting(flow.step) && names_command(state, line) {
        let mut fx = close(state);
        say(state, CellKind::ResultDim, CANCELLED);
        fx.push(Effect::Redraw);
        return Answered::PassOn(fx);
    }
    if flow.kind == Kind::Error && flow.step == Step::Attach && !yes(line) {
        let fx = close(state);
        if no(line) {
            say(state, CellKind::ResultDim, NOT_SENT);
            let mut fx = fx;
            fx.push(Effect::Redraw);
            return Answered::Taken(fx);
        }
        return Answered::PassOn(fx);
    }
    if !line.trim().is_empty() {
        state.echo_user(line);
    }
    let fx = match flow.step {
        Step::Describe => {
            describe(state, line.trim());
            Vec::new()
        }
        Step::Attach if yes(line) => {
            set_step(state, Step::Staging);
            vec![Effect::Feedback(Job::Stage(flow.id))]
        }
        Step::Attach if no(line) => send(state, None),
        Step::Attach => reask(state, ASK_ATTACH),
        Step::Confirm if yes(line) => {
            let staged = flow.staged.clone();
            send(state, staged)
        }
        Step::Confirm if no(line) => {
            let mut fx = close(state);
            say(state, CellKind::ResultDim, CANCELLED);
            fx.push(Effect::Redraw);
            fx
        }
        Step::Confirm => reask(state, ASK_UPLOAD),
        Step::Export if yes(line) => {
            let report = report_of(&flow, flow.staged.clone());
            set_step(state, Step::Sending);
            vec![Effect::Feedback(Job::Export(report))]
        }
        Step::Export if no(line) => {
            let mut fx = close(state);
            say(state, CellKind::ResultDim, NOT_SENT);
            fx.push(Effect::Redraw);
            fx
        }
        Step::Export => reask(state, ASK_EXPORT),
        Step::Staging | Step::Sending => Vec::new(),
    };
    let mut fx = fx;
    fx.push(Effect::Redraw);
    Answered::Taken(fx)
}

fn set_step(state: &mut UiState, step: Step) {
    if let Some(flow) = state.feedback.flow.as_mut() {
        flow.step = step;
    }
}

fn report_of(flow: &Flow, attached: Option<Staged>) -> Report {
    Report {
        kind: flow.kind,
        description: flow.description.clone(),
        diagnostics: flow.diagnostics.clone(),
        attached,
        key: flow.key.clone(),
    }
}

fn send(state: &mut UiState, attached: Option<Staged>) -> Vec<Effect> {
    let Some(flow) = state.feedback.flow.as_mut() else {
        return Vec::new();
    };
    flow.step = Step::Sending;
    let mut fx = Vec::new();
    if attached.is_none()
        && let Some(staged) = flow.staged.take()
    {
        fx.push(Effect::Feedback(Job::Discard(staged.dir)));
    }
    let report = report_of(flow, attached);
    say(state, CellKind::ResultDim, SENDING);
    fx.push(Effect::RedrawNow);
    fx.push(Effect::AfterFrame(Box::new(Effect::Feedback(Job::Send(
        report,
    )))));
    fx
}

pub fn done(state: &mut UiState, done: Done) -> Vec<Effect> {
    if let Done::Staged(id, result) = &done
        && state.feedback.flow.as_ref().is_none_or(|f| f.id != *id)
    {
        return match result {
            Ok(Some(preview)) => vec![Effect::Feedback(Job::Discard(preview.staged.dir.clone()))],
            _ => Vec::new(),
        };
    }
    if state.feedback.flow.is_none() {
        return Vec::new();
    }
    let mut fx = match done {
        Done::Staged(_, Ok(Some(preview))) => {
            say(state, CellKind::CommandResult, &preview_text(&preview));
            if let Some(flow) = state.feedback.flow.as_mut() {
                flow.staged = Some(preview.staged);
                flow.step = Step::Confirm;
            }
            Vec::new()
        }
        Done::Staged(_, Ok(None)) if error_flow(state) => {
            say(state, CellKind::ResultDim, NOTHING_SAVED_ERROR);
            close(state)
        }
        Done::Staged(_, Ok(None)) => {
            say(state, CellKind::ResultDim, NOTHING_SAVED);
            send(state, None)
        }
        Done::Staged(_, Err(err)) if error_flow(state) => {
            say(
                state,
                CellKind::ResultWarn,
                &format!(
                    "The session files could not be attached: {}; nothing more was sent.",
                    super::load_failure::in_words(&err)
                ),
            );
            close(state)
        }
        Done::Staged(_, Err(err)) => {
            say(
                state,
                CellKind::ResultWarn,
                &format!(
                    "The session files could not be attached: {}; sending the report without them.",
                    super::load_failure::in_words(&err)
                ),
            );
            send(state, None)
        }
        Done::Sent(Ok(outcome)) => sent(state, outcome),
        Done::Sent(Err(err)) => {
            say(
                state,
                CellKind::ResultDanger,
                &format!("The report could not be sent ({err})."),
            );
            close(state)
        }
        Done::Exported(result) => {
            match result {
                Ok(path) => say(
                    state,
                    CellKind::CommandResult,
                    &format!("Saved the report to {path}"),
                ),
                Err(err) => say(
                    state,
                    CellKind::ResultDanger,
                    &format!("The zip could not be written: {err}"),
                ),
            }
            close(state)
        }
    };
    fx.push(Effect::Redraw);
    fx
}

fn error_flow(state: &UiState) -> bool {
    state
        .feedback
        .flow
        .as_ref()
        .is_some_and(|f| f.kind == Kind::Error)
}

fn sent(state: &mut UiState, outcome: Outcome) -> Vec<Effect> {
    let kind = state.feedback.flow.as_ref().map(|f| f.kind);
    if outcome.outcome == "accepted" {
        let id = outcome.id.unwrap_or_default();
        let text = match kind {
            Some(Kind::Bug) => format!("Thanks! Bug reported as {id}."),
            _ => format!("Thanks! Sent as {id}."),
        };
        say(state, CellKind::CommandResult, &text);
        return close(state);
    }
    say(state, CellKind::ResultDanger, &failure_text(&outcome));
    if let Some(flow) = state.feedback.flow.as_mut() {
        flow.key = outcome.key;
        flow.step = Step::Export;
    }
    say(state, CellKind::CommandResult, ASK_EXPORT);
    Vec::new()
}

pub fn failure_text(outcome: &Outcome) -> String {
    match outcome.outcome.as_str() {
        "too_large" => {
            "The feedback service refused the report as too large (HTTP 413).".to_string()
        }
        "refused" => {
            let status = outcome.status.unwrap_or_default();
            match outcome.message.as_deref().filter(|m| !m.is_empty()) {
                Some(message) => {
                    format!("The feedback service refused the report (HTTP {status}: {message}).")
                }
                None => format!("The feedback service refused the report (HTTP {status})."),
            }
        }
        _ => format!(
            "The report could not be sent ({}).",
            outcome.reason.as_deref().unwrap_or(&outcome.outcome)
        ),
    }
}

pub fn size_text(bytes: u64) -> String {
    let value = bytes as f64;
    if bytes < 1024 {
        format!("{bytes} B")
    } else if bytes < 1024 * 1024 {
        format!("{:.1} KiB", value / 1024.0)
    } else {
        format!("{:.1} MiB", value / (1024.0 * 1024.0))
    }
}

pub fn preview_text(preview: &Preview) -> String {
    let mut text = format!(
        "These files will be uploaded to {}, with the secrets found masked:\n",
        preview.origin
    );
    for file in &preview.files {
        let masked = match file.masked_lines {
            0 => "no secrets found".to_string(),
            1 => "secrets masked on 1 line".to_string(),
            n => format!("secrets masked on {n} lines"),
        };
        text.push_str(&format!(
            "  {}  {}  {masked}\n",
            file.name,
            size_text(file.bytes)
        ));
    }
    text.push_str(&format!(
        "  total {}\n{ASK_UPLOAD}",
        size_text(preview.total_bytes)
    ));
    text
}

pub fn diagnostics_of(error: Option<&ModelError>) -> String {
    let mut fields = serde_json::Map::new();
    fields.insert("stop_reason".into(), "api_error".into());
    if let Some(error) = error {
        if !error.category.is_empty() {
            fields.insert("category".into(), error.category.clone().into());
        }
        if let Some(retry) = &error.retry {
            fields.insert("retry".into(), retry.clone().into());
        }
        if let Some(code) = &error.code {
            fields.insert("code".into(), code.clone().into());
        }
        if let Some(status) = error.http_status {
            fields.insert("http_status".into(), status.into());
        }
        if let Some(request_id) = &error.request_id {
            fields.insert("request_id".into(), request_id.clone().into());
        }
        if let Some(attempts) = error.attempts {
            fields.insert("attempts".into(), attempts.into());
        }
    }
    serde_json::Value::Object(fields).to_string()
}

pub fn after_model_error(state: &mut UiState) -> Vec<Effect> {
    let diagnostics = diagnostics_of(state.model_error.as_ref());
    let mut fx = Vec::new();
    if state.feedback.reported.len() < MAX_ERROR_REPORTS
        && state.feedback.reported.insert(diagnostics.clone())
    {
        fx.push(Effect::Feedback(Job::Automatic(diagnostics.clone())));
    }
    if state.feedback.prompted || state.feedback.flow.is_some() {
        return fx;
    }
    if !state.feedback.prompt {
        state.feedback.prompted = true;
        say(state, CellKind::ResultDim, HINT_BUG);
        return fx;
    }
    if !state.queued.is_empty() {
        return fx;
    }
    state.feedback.prompted = true;
    let id = next_id(state);
    state.feedback.flow = Some(Flow {
        id,
        kind: Kind::Error,
        step: Step::Attach,
        description: String::new(),
        diagnostics: Some(diagnostics),
        staged: None,
        key: None,
    });
    say(state, CellKind::CommandResult, ASK_ERROR_SESSION);
    fx
}

pub fn new_session(state: &mut UiState) -> Vec<Effect> {
    state.feedback.prompted = false;
    state.feedback.reported.clear();
    close(state)
}
