use std::time::Duration;
use std::time::Instant;

use super::Effect;
use super::Phase;
use super::UiState;

pub const STUCK_AFTER: Duration = Duration::from_secs(3);
pub const UNSAVED_TURN: &str = "This turn is not saved yet.";
pub const STOPPING: &str = "Stopping…";
pub const EXIT_HELD: &str = "Exits after this reply. Run /exit again to stop it now.";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExitKey {
    CtrlC,
    CtrlD,
    Command,
}

impl ExitKey {
    fn again(self) -> &'static str {
        match self {
            ExitKey::CtrlC => crate::l10n::stopping_ctrl_c_again(),
            ExitKey::CtrlD => crate::l10n::stopping_ctrl_d_again(),
            ExitKey::Command => crate::l10n::stopping_exit_again(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Stopping {
    pub since: Instant,
    pub forcing: Option<ExitKey>,
}

pub fn current(state: &UiState) -> Option<Stopping> {
    match &state.phase {
        Phase::Generating(g) => g.stopping,
        Phase::Input => None,
    }
}

pub fn began(state: &mut UiState) {
    let now = state.clock;
    state.wait_status = None;
    if let Phase::Generating(g) = &mut state.phase {
        g.stopping.get_or_insert(Stopping {
            since: now,
            forcing: None,
        });
    }
}

pub fn stuck(state: &UiState) -> bool {
    current(state).is_some_and(|s| state.clock.saturating_duration_since(s.since) >= STUCK_AFTER)
}

pub fn exit_asked(state: &mut UiState, key: ExitKey) -> Vec<Effect> {
    let Some(stopping) = current(state) else {
        began(state);
        return vec![Effect::Abort, Effect::RedrawNow];
    };
    if stopping.forcing.is_some() {
        return force_quit(state);
    }
    if stuck(state)
        && let Phase::Generating(g) = &mut state.phase
    {
        g.stopping = Some(Stopping {
            forcing: Some(key),
            ..stopping
        });
    }
    vec![Effect::RedrawNow]
}

fn force_quit(state: &mut UiState) -> Vec<Effect> {
    let draft = state.draft_text();
    if !draft.trim().is_empty() {
        state.push_history(&draft);
    }
    state.forced_exit = true;
    vec![Effect::Quit]
}

pub fn waiting_tool(state: &UiState) -> Option<&str> {
    match &state.phase {
        Phase::Generating(g) => g.tools.last().map(|(_, name)| name.as_str()),
        Phase::Input => None,
    }
}

pub fn exit_held(state: &UiState) -> bool {
    state.is_generating()
        && state
            .queued
            .iter()
            .any(|q| crate::commands::asks_to_exit(&q.text))
}

pub fn hint(state: &UiState) -> Option<String> {
    let Some(stopping) = current(state) else {
        return exit_held(state).then(|| crate::l10n::stopping_exit_held().to_string());
    };
    if let Some(key) = stopping.forcing {
        return Some(crate::l10n::stopping_force_quit(&key.again()));
    }
    let mut text = match waiting_tool(state) {
        Some(tool) => crate::l10n::stopping_tool_unresponsive(&tool),
        None => crate::l10n::stopping_in_progress().to_string(),
    };
    if stuck(state) {
        text.push_str(crate::l10n::stopping_ctrl_c_quit_suffix());
    }
    Some(text)
}
