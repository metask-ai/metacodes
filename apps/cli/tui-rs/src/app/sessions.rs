use std::time::SystemTime;
use std::time::UNIX_EPOCH;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use serde::Deserialize;

use super::Effect;
use super::UiState;
use super::calls::Ask;
use crate::kernel::event::SavedMessage;
use crate::transcript::CellKind;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct SessionEntry {
    pub session_id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub message_count: u64,
    #[serde(default)]
    pub last_modified_ns: i128,
}

#[derive(Debug, Clone, Deserialize)]
struct SessionList {
    #[serde(default)]
    sessions: Vec<SessionEntry>,
}

pub const LIST_MAX: usize = 10;
pub const EMPTY: &str = "No previous sessions in this project.";
pub const NO_TITLE: &str = "(no title)";
pub const DISMISSED: &str = "Resume picker dismissed";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Step {
    None,
    Redraw,
    Close,
    Resume(usize),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Picker {
    pub sessions: Vec<SessionEntry>,
    pub now_ns: i128,
    pub sel: usize,
    pub top: usize,
}

pub fn list_rows(term_rows: usize) -> usize {
    super::help::list_rows(term_rows, 10)
}

impl Picker {
    pub fn new(sessions: Vec<SessionEntry>, now_ns: i128) -> Self {
        Self {
            sessions,
            now_ns,
            sel: 0,
            top: 0,
        }
    }

    pub fn key(&mut self, key: KeyEvent) -> Step {
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
        if ctrl && key.code == KeyCode::Char('c') {
            return Step::Close;
        }
        if ctrl || key.modifiers.contains(KeyModifiers::ALT) {
            return Step::None;
        }
        match key.code {
            KeyCode::Esc => Step::Close,
            KeyCode::Up if self.sel > 0 => {
                self.sel -= 1;
                Step::Redraw
            }
            KeyCode::Down if self.sel + 1 < self.sessions.len() => {
                self.sel += 1;
                Step::Redraw
            }
            KeyCode::Enter if self.sel < self.sessions.len() => Step::Resume(self.sel),
            _ => Step::None,
        }
    }

    pub fn scroll_into_view(&mut self, visible: usize) {
        let total = self.sessions.len();
        if total == 0 || visible == 0 {
            return;
        }
        self.sel = self.sel.min(total - 1);
        if self.sel < self.top {
            self.top = self.sel;
        }
        if self.sel >= self.top + visible {
            self.top = self.sel + 1 - visible;
        }
    }

    pub fn age(&self, entry: &SessionEntry) -> String {
        ago(self.now_ns, entry.last_modified_ns)
    }
}

pub fn now_ns() -> i128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos() as i128)
}

pub fn ago(now_ns: i128, then_ns: i128) -> String {
    if then_ns <= 0 {
        return "unknown time".to_string();
    }
    let secs = (now_ns - then_ns).max(0) / 1_000_000_000;
    match secs {
        0..60 => "just now".to_string(),
        60..3600 => format!("{}m ago", secs / 60),
        3600..86_400 => format!("{}h ago", secs / 3600),
        _ => format!("{}d ago", secs / 86_400),
    }
}

pub fn shown(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    crate::transcript::tool_card::append_printable(&mut out, text);
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

pub fn raw_title(entry: &SessionEntry) -> Option<&str> {
    let trimmed = entry.title.trim();
    (!trimmed.is_empty()).then_some(trimmed)
}

pub fn title(entry: &SessionEntry) -> String {
    raw_title(entry)
        .map(shown)
        .filter(|title| !title.is_empty())
        .unwrap_or_else(|| NO_TITLE.to_string())
}

pub fn terminal_title(entry: &SessionEntry) -> Option<String> {
    raw_title(entry)
        .map(crate::term::title::sanitize)
        .filter(|title| !title.is_empty())
}

pub fn session_title_in(list: &[SessionEntry], session_id: &str) -> Option<String> {
    list.iter()
        .find(|entry| entry.session_id == session_id)
        .and_then(terminal_title)
}

pub fn current_title<K: crate::kernel::Kernel + ?Sized>(
    kernel: &mut K,
    session_id: Option<&str>,
) -> Option<Option<String>> {
    let owned = match session_id {
        Some(id) => id.to_string(),
        None => kernel.resume_id()?,
    };
    let crate::kernel::Reply::Json(json) = kernel.call(&crate::kernel::Call::ListSessions).ok()?
    else {
        return None;
    };
    let list = parse(&json).ok()?;
    Some(session_title_in(&list, &owned))
}

pub fn report(picker: &Picker) -> String {
    if picker.sessions.is_empty() {
        return format!("{EMPTY}\n");
    }
    let mut out = "Recent sessions (most recent first):\n".to_string();
    for (i, e) in picker.sessions.iter().take(LIST_MAX).enumerate() {
        out.push_str(&format!(
            "  {}) {}  {}  ({} msgs, model={}, {})\n",
            i + 1,
            shown(&e.session_id),
            title(e),
            e.message_count,
            shown(&e.model),
            picker.age(e)
        ));
    }
    out.push_str("\nUse /resume <id> (or /resume <N>) to load a session.\n");
    out
}

pub fn key(state: &mut UiState, key: KeyEvent) -> Vec<Effect> {
    let Some(picker) = &mut state.resume_picker else {
        return Vec::new();
    };
    let step = picker.key(key);
    picker.scroll_into_view(list_rows(state.height as usize));
    match step {
        Step::None => Vec::new(),
        Step::Redraw => vec![Effect::Redraw],
        Step::Close => {
            state.resume_picker = None;
            state.close_segment();
            state.transcript.push(CellKind::ResultDim, DISMISSED);
            state.transcript.scroll_to_bottom();
            vec![Effect::Redraw]
        }
        Step::Resume(index) => {
            let Some(picker) = state.resume_picker.take() else {
                return Vec::new();
            };
            let id = picker.sessions[index].session_id.clone();
            let line = format!("/resume {id}");
            state.close_segment();
            if state.is_generating() {
                return super::submit(state, line);
            }
            vec![Effect::Kernel(Ask::Resume { id, line }), Effect::Redraw]
        }
    }
}

pub fn parse(json: &str) -> Result<Vec<SessionEntry>, String> {
    serde_json::from_str::<SessionList>(json)
        .map(|l| l.sessions)
        .map_err(|e| e.to_string())
}

pub fn find<'a>(list: &'a [SessionEntry], arg: &str) -> Option<&'a SessionEntry> {
    if let Ok(n) = arg.parse::<usize>()
        && n >= 1
        && n <= list.len()
    {
        return Some(&list[n - 1]);
    }
    named(list, arg)
}

pub fn named<'a>(list: &'a [SessionEntry], id_or_prefix: &str) -> Option<&'a SessionEntry> {
    list.iter()
        .find(|e| e.session_id == id_or_prefix)
        .or_else(|| {
            list.iter()
                .find(|e| !id_or_prefix.is_empty() && e.session_id.starts_with(id_or_prefix))
        })
}

fn say(state: &mut UiState, text: &str) -> Vec<Effect> {
    state.push_result(text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

pub fn listed(state: &mut UiState, arg: &str, json: &str) -> Vec<Effect> {
    let list = match parse(json) {
        Ok(list) => list,
        Err(err) => return say(state, &format!("listSessions failed: {err}")),
    };
    if arg.is_empty() {
        state.resume_picker = Some(Picker::new(list, now_ns()));
        return vec![Effect::Redraw];
    }
    match find(&list, arg) {
        Some(e) => vec![Effect::Kernel(Ask::Resume {
            id: e.session_id.clone(),
            line: format!("/resume {arg}"),
        })],
        None => say(state, &format!("No session matching '{arg}'")),
    }
}

pub fn resumed(state: &mut UiState, line: &str, messages: &[SavedMessage]) -> Vec<Effect> {
    state.transcript.clear();
    state.tool_cells.clear();
    state.segment_cell = None;
    state.goal_status = None;
    state.session_title = None;
    state.loop_remaining = None;
    state.session_epoch = state.session_epoch.wrapping_add(1);
    state.context_tokens = 0;
    state.usage = crate::kernel::event::Usage::default();
    state.tasks.clear();
    state.agents.clear();
    state.switcher = super::agents::AgentSwitcher::default();
    state.push_banner();
    super::replay(state, messages);
    state.echo_user(line);
    state.transcript.push(
        CellKind::CommandResult,
        &super::resumed_summary(messages.len()),
    );
    state.transcript.scroll_to_bottom();
    let mut fx = super::feedback::new_session(state);
    fx.push(Effect::Kernel(Ask::GoalRefresh {
        epoch: state.session_epoch,
    }));
    fx.push(super::reports::ask(
        super::reports::Purpose::RefreshContext,
        crate::kernel::Slot::Describe,
        "{}".into(),
    ));
    fx.push(Effect::ClearAndRedraw);
    fx
}
