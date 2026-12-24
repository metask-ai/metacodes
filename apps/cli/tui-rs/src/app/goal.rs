use serde::Deserialize;

use super::Effect;
use super::UiState;
use super::calls::Ask;
use super::share_text::goal_only_here;
use crate::kernel::Call;
use crate::kernel::GoalAction;
use crate::kernel::GoalCall;
use crate::kernel::Kernel;
use crate::kernel::Reply;
use crate::kernel::WakeupStop;
use crate::kernel::share::ContentId;
use crate::transcript::Cell;
use crate::transcript::CellKind;
use crate::transcript::Logical;
use crate::transcript::Wrap;
use crate::view::theme;
use ratatui::style::Modifier;
use ratatui::style::Style;
use ratatui::text::Span;

pub const USAGE: &str = "usage: /goal [view|set <objective>|edit <objective>|budget <tokens|none>|pause|resume|run [n]|stop|complete|blocked|clear]";
pub const HELP: &str = "Goal commands:
  /goal                         Show current goal
  /goal set <objective>         Create or replace the session goal
  /goal edit <objective>        Edit the current objective
  /goal budget <tokens|none>    Set or clear token budget
  /goal pause|resume            Pause the goal, or make it active again
  /goal run [n]                 Keep working toward the goal for up to n turns (10 by default)
  /goal stop                    Stop working toward the goal
  /goal complete|blocked        Mark final status
  /goal clear                   Remove the goal";
pub const MAX_OBJECTIVE_CODEPOINTS: usize = 4000;
pub const BUDGET_REACHED: &str = "[goal budget reached]";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GoalCommand {
    View,
    Help,
    Clear,
    Set(String),
    Edit(String),
    Budget(Option<u64>),
    Pause,
    Resume,
    Complete,
    Blocked,
    Run(u32),
    Stop,
    Invalid,
}

fn continuations(raw: &str) -> Option<u32> {
    let text = raw.trim_matches([' ', '\t']);
    if text.is_empty() {
        return Some(10);
    }
    match text.parse::<u32>() {
        Ok(0) | Err(_) => None,
        Ok(n) => Some(n),
    }
}

pub fn parse(rest: &str) -> GoalCommand {
    let rest = rest.trim_matches([' ', '\t']);
    let trim = |s: &str| s.trim_matches([' ', '\t']).to_string();
    match rest {
        "" | "view" | "status" => return GoalCommand::View,
        "help" => return GoalCommand::Help,
        "clear" => return GoalCommand::Clear,
        "pause" => return GoalCommand::Pause,
        "resume" => return GoalCommand::Resume,
        "complete" => return GoalCommand::Complete,
        "blocked" | "block" => return GoalCommand::Blocked,
        "stop" => return GoalCommand::Stop,
        _ => {}
    }
    if let Some(objective) = rest.strip_prefix("set ") {
        return GoalCommand::Set(trim(objective));
    }
    if let Some(objective) = rest.strip_prefix("edit ") {
        return GoalCommand::Edit(trim(objective));
    }
    if let Some(arg) = rest.strip_prefix("budget ") {
        let arg = arg.trim_matches([' ', '\t']);
        if arg == "none" || arg == "clear" {
            return GoalCommand::Budget(None);
        }
        return match arg.parse::<u64>() {
            Ok(b) => GoalCommand::Budget(Some(b)),
            Err(_) => GoalCommand::Invalid,
        };
    }
    if rest == "run" || rest.starts_with("run ") {
        return match continuations(&rest[3..]) {
            Some(n) => GoalCommand::Run(n),
            None => GoalCommand::Invalid,
        };
    }
    GoalCommand::Invalid
}

#[derive(Debug, Clone, Deserialize)]
pub struct Goal {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub objective: String,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub token_budget: Option<u64>,
    #[serde(default)]
    pub tokens_used: u64,
}

#[derive(Debug, Clone, Deserialize)]
struct Doc {
    goal: Option<Goal>,
}

pub fn decode(json: &str) -> Option<Goal> {
    serde_json::from_str::<Doc>(json).ok().and_then(|d| d.goal)
}

pub fn describe(goal: Option<&Goal>) -> String {
    let Some(g) = goal else {
        return "No goal set. Use /goal set <objective>.".to_string();
    };
    let budget = match g.token_budget {
        Some(budget) if budget > 0 => format!(
            "  budget:  {budget} tokens ({} used, {} left)",
            g.tokens_used,
            budget.saturating_sub(g.tokens_used)
        ),
        _ => format!("  budget:  none ({} tokens used)", g.tokens_used),
    };
    format!(
        "Goal [{}]\n  id:      {}\n  target:  {}\n{budget}",
        g.status, g.id, g.objective
    )
}

pub fn error_text(err: &str) -> String {
    let table = [
        ("EmptyObjective", "empty objective"),
        (
            "ObjectiveTooLong",
            "objective is longer than 4000 characters",
        ),
        ("InvalidObjective", "objective is not valid UTF-8"),
        ("NoGoal", "no goal set"),
        ("InvalidBudget", "invalid budget"),
        ("GoalNotActive", "only an active goal can be paused"),
        (
            "BudgetExhausted",
            "the token budget is used up; raise it with /goal budget <tokens> or clear it with /goal budget none",
        ),
        (
            "GoalComplete",
            "the goal is complete; /goal resume reopens it",
        ),
    ];
    for (name, text) in table {
        if err.contains(name) {
            return text.to_string();
        }
    }
    err.to_string()
}

fn say(state: &mut UiState, kind: CellKind, text: &str) -> Vec<Effect> {
    state.transcript.push(kind, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn failed(state: &mut UiState, err: &str) -> Vec<Effect> {
    say(
        state,
        CellKind::ResultDanger,
        &format!("/goal failed: {}", error_text(err)),
    )
}

fn objective_error(objective: &str) -> Option<&'static str> {
    if objective.is_empty() {
        return Some("EmptyObjective");
    }
    if objective.chars().count() > MAX_OBJECTIVE_CODEPOINTS {
        return Some("ObjectiveTooLong");
    }
    None
}

pub fn command(state: &mut UiState, args: &str) -> Vec<Effect> {
    let call = match parse(args) {
        GoalCommand::View => GoalCall::Get,
        GoalCommand::Help => return say(state, CellKind::CommandResult, HELP),
        GoalCommand::Clear => GoalCall::Clear,
        GoalCommand::Set(objective) => {
            if let Some(err) = objective_error(&objective) {
                return failed(state, err);
            }
            GoalCall::Set(objective)
        }
        GoalCommand::Edit(objective) => {
            if let Some(err) = objective_error(&objective) {
                return failed(state, err);
            }
            GoalCall::Edit(objective)
        }
        GoalCommand::Budget(budget) => GoalCall::Budget(budget),
        GoalCommand::Pause => GoalCall::Action(GoalAction::Pause),
        GoalCommand::Resume => GoalCall::Action(GoalAction::Activate),
        GoalCommand::Complete => GoalCall::Action(GoalAction::Complete),
        GoalCommand::Blocked => GoalCall::Action(GoalAction::Block),
        GoalCommand::Run(n) => return vec![Effect::Kernel(Ask::GoalRun(n))],
        GoalCommand::Stop => return stop_loop(state),
        GoalCommand::Invalid => return say(state, CellKind::CommandResult, USAGE),
    };
    vec![Effect::Kernel(Ask::Goal(call))]
}

pub const WAKEUP_CANCELLED: &str = "[scheduled wakeup cancelled]";
pub const LOOP_WAITS_FOR_WAKEUP: &str = "[loop continuation waits for the scheduled wakeup]";
pub const WAKEUP_HOLDS_LOOP: &str = "WakeupPending";
pub const GOAL_STAYS_ACTIVE: &str =
    "The goal is still active; fix the cause, then /goal run to continue.";

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Settled {
    pub status: Option<String>,
    pub paused: bool,
    pub failed: Option<String>,
    pub unsaved: Option<String>,
}

pub fn settle<K: Kernel + ?Sized>(
    kernel: &mut K,
    opened: &ContentId,
    current: &ContentId,
) -> Settled {
    let status = match kernel.call(&Call::Goal(GoalCall::Get)) {
        Ok(Reply::Json(json)) => decode(&json).map(|goal| goal.status),
        Ok(_) => None,
        Err(why) => {
            return Settled {
                failed: Some(why),
                ..Settled::default()
            };
        }
    };
    if status.as_deref() != Some("active") || kernel.goal_anchor().as_ref() == Some(opened) {
        if status.is_some() && current != opened {
            kernel.store_goal_anchor(Some(current));
        }
        return Settled {
            status,
            ..Settled::default()
        };
    }
    let paused = match kernel.call(&Call::Goal(GoalCall::Action(GoalAction::Pause))) {
        Ok(Reply::Json(json)) => decode(&json).map(|goal| goal.status),
        Ok(Reply::GoalUnsaved { json, why }) => {
            return Settled {
                status: decode(&json).map(|goal| goal.status),
                paused: true,
                unsaved: Some(why),
                ..Settled::default()
            };
        }
        Ok(_) => status,
        Err(why) => {
            return Settled {
                status,
                failed: Some(why),
                ..Settled::default()
            };
        }
    };
    kernel.store_goal_anchor(Some(current));
    Settled {
        status: paused,
        paused: true,
        ..Settled::default()
    }
}

pub fn stop_loop(state: &mut UiState) -> Vec<Effect> {
    state.loop_remaining = None;
    let mut fx = say(state, CellKind::CommandResult, "Loop continuation stopped.");
    if state.is_generating() {
        state.wakeup_stop_owed = true;
    } else {
        fx.push(Effect::StopWakeup);
    }
    fx
}

pub fn wakeup_stopped(state: &mut UiState, result: Result<WakeupStop, String>) -> Vec<Effect> {
    state.wakeup_stop_owed = matches!(result, Ok(WakeupStop::Unlisted));
    match result {
        Ok(WakeupStop::Unlisted | WakeupStop::Absent) => Vec::new(),
        Ok(WakeupStop::Cancelled) => say(state, CellKind::ResultDim, WAKEUP_CANCELLED),
        Err(err) => say(
            state,
            CellKind::ResultDanger,
            &format!("could not cancel the scheduled wakeup: {err}"),
        ),
    }
}

fn show(state: &mut UiState, text: &str) -> Vec<Effect> {
    let lines = text
        .split('\n')
        .enumerate()
        .map(|(i, line)| {
            let lead = if i == 0 { "  ⎿  " } else { "     " };
            let spans = match line.strip_prefix("Goal [") {
                Some(rest) => vec![
                    Span::styled("Goal", Style::default().add_modifier(Modifier::BOLD)),
                    Span::raw(format!(" [{rest}")),
                ],
                None => vec![Span::raw(line.to_string())],
            };
            Logical::spans(lead, "     ", theme::dim(), spans, Wrap::Word)
        })
        .collect();
    let mut cell = Cell::lines(lines);
    cell.text = text.to_string();
    state.transcript.push_cell(cell);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

pub fn reply(state: &mut UiState, call: &GoalCall, outcome: Result<Reply, String>) -> Vec<Effect> {
    let (json, unsaved) = match outcome {
        Ok(Reply::Json(json)) => (json, None),
        Ok(Reply::GoalUnsaved { json, why }) => (json, Some(why)),
        Ok(_) => (String::new(), None),
        Err(err) => return failed(state, &err),
    };
    let goal = decode(&json);
    state.goal_status = goal.as_ref().map(|g| g.status.clone());
    let text = match call {
        GoalCall::Clear => "Goal cleared.".to_string(),
        GoalCall::Set(_) => format!("Goal set.\n{}", describe(goal.as_ref())),
        GoalCall::Edit(_) => format!("Goal updated.\n{}", describe(goal.as_ref())),
        GoalCall::Get | GoalCall::Budget(_) | GoalCall::Action(_) => describe(goal.as_ref()),
    };
    let fx = show(state, &text);
    match unsaved {
        Some(why) => say(state, CellKind::Warning, &goal_only_here(&why)),
        None => fx,
    }
}

pub fn loop_status(state: &UiState, goal: Option<&Goal>) -> String {
    let mut text = match state.loop_remaining {
        Some(n) => format!("Loop continuation: on ({n} remaining)"),
        None => "Loop continuation: off".to_string(),
    };
    match goal {
        Some(g) => text.push_str(&format!("\nGoal status: {}", g.status)),
        None => text.push_str("\nNo goal set."),
    }
    text
}

pub fn run_reply(state: &mut UiState, n: u32, outcome: Result<Reply, String>) -> Vec<Effect> {
    let json = match outcome {
        Ok(Reply::Json(json)) => json,
        Ok(_) => String::new(),
        Err(err) => return failed(state, &err),
    };
    let goal = decode(&json);
    state.goal_status = goal.as_ref().map(|g| g.status.clone());
    let Some(g) = goal.as_ref() else {
        return say(
            state,
            CellKind::CommandResult,
            "Set a goal first: /goal set <objective>",
        );
    };
    if g.status != "active" {
        return say(
            state,
            CellKind::CommandResult,
            "Goal must be active before loop continuation can start.",
        );
    }
    state.loop_remaining = Some(n);
    let text = loop_status(state, goal.as_ref());
    let mut fx = say(state, CellKind::CommandResult, &text);
    fx.extend(next_continuation(state));
    fx
}

pub fn next_continuation(state: &mut UiState) -> Vec<Effect> {
    let Some(n) = state.loop_remaining else {
        return Vec::new();
    };
    if n == 0 || state.is_generating() || !state.queued.is_empty() {
        return Vec::new();
    }
    if state.info.unbound.is_some() {
        state.loop_remaining = None;
        return crate::app::refuse_unbound(state, "").unwrap_or_default();
    }
    let left = n - 1;
    state.loop_remaining = Some(left);
    state.transcript.push(
        CellKind::ResultDim,
        &format!("[loop continuation: {left} remaining]"),
    );
    state.transcript.scroll_to_bottom();
    vec![Effect::Kernel(Ask::GoalContinue)]
}

pub fn stop_loop_after_failure(state: &mut UiState, why: Option<&str>) -> Vec<Effect> {
    if state.loop_remaining.take().is_none() {
        return Vec::new();
    }
    let mut text = String::from("[loop continuation stopped");
    if let Some(why) = why.filter(|why| !why.is_empty()) {
        text.push_str(": ");
        crate::transcript::tool_card::append_printable(&mut text, why);
    }
    text.push_str("]\n");
    text.push_str(GOAL_STAYS_ACTIVE);
    state.transcript.push(CellKind::Warning, &text);
    state.transcript.scroll_to_bottom();
    Vec::new()
}

pub fn held_by_wakeup(state: &mut UiState) -> Vec<Effect> {
    if let Some(n) = state.loop_remaining {
        state.loop_remaining = Some(n + 1);
    }
    state
        .transcript
        .push(CellKind::ResultDim, LOOP_WAITS_FOR_WAKEUP);
    state.transcript.scroll_to_bottom();
    Vec::new()
}

pub fn after_run(state: &mut UiState, aborted: bool) -> Vec<Effect> {
    if state.loop_remaining.is_some() && state.goal_status.as_deref() == Some("budget_limited") {
        state.loop_remaining = None;
        state.transcript.push(CellKind::ResultDim, BUDGET_REACHED);
        return Vec::new();
    }
    match state.loop_remaining {
        None => Vec::new(),
        Some(_) if state.goal_status.as_deref().is_some_and(|s| s != "active") => {
            state.loop_remaining = None;
            Vec::new()
        }
        Some(_) if aborted => {
            state.loop_remaining = None;
            Vec::new()
        }
        Some(0) => {
            state.loop_remaining = None;
            state.transcript.push(
                CellKind::ResultDim,
                "[loop continuation stopped: limit reached]",
            );
            Vec::new()
        }
        Some(_) => next_continuation(state),
    }
}
