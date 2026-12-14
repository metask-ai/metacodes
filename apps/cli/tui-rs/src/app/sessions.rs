use ratatui::style::Color;
use ratatui::style::Style;
use ratatui::text::Span;
use serde::Deserialize;

use super::Effect;
use super::UiState;
use super::calls::Ask;
use super::calls::push_spans;
use crate::kernel::event::SavedMessage;
use crate::transcript::CellKind;
use crate::view::theme;

#[derive(Debug, Clone, Deserialize)]
pub struct SessionEntry {
    pub session_id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub message_count: u64,
}

#[derive(Debug, Clone, Deserialize)]
struct SessionList {
    #[serde(default)]
    sessions: Vec<SessionEntry>,
}

pub const LIST_MAX: usize = 10;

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
        if list.is_empty() {
            return say(state, "No previous sessions in this project.");
        }
        let mut rows = vec![vec![Span::raw("Recent sessions (most recent first):")]];
        for (i, e) in list.iter().take(LIST_MAX).enumerate() {
            let title = if e.title.is_empty() {
                "(no title)"
            } else {
                &e.title
            };
            rows.push(vec![
                Span::raw("  "),
                Span::styled(format!("{})", i + 1), theme::accent()),
                Span::raw(" "),
                Span::styled(e.session_id.clone(), Style::default().fg(Color::DarkGray)),
                Span::raw(format!(
                    "  {title}  ({} msgs, model={})",
                    e.message_count, e.model
                )),
            ]);
        }
        rows.push(Vec::new());
        rows.push(vec![Span::raw(
            "Use /resume <id> (or /resume <N>) to load a session.",
        )]);
        push_spans(state, rows);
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
        &format!(
            "Resumed session ({} messages). Continue by sending a message.",
            messages.len()
        ),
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
