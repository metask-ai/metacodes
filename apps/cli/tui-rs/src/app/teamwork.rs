use std::time::Duration;
use std::time::Instant;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use serde_json::Value;
use serde_json::json;

use super::Effect;
use super::UiState;
use super::calls::Ask;
use super::preview;
use super::reports::Purpose;
use super::reports::ask;
use crate::kernel::Slot;
use crate::transcript::CellKind;

pub const PREPARING: &str = "Preparing the teamwork run; unless the request says [skip-interview], the interviewer drafts the task first…";
pub const APPROVE_PROMPT: &str = "Approve and start? [y]es / [e]dit / [n]o: ";
pub const EDIT_PROMPT: &str = "Type the task statement to approve instead:";
pub const CANCEL_PENDING: &str =
    "The interview cannot be stopped early; it is cancelled once the interviewer returns.";
pub const ESCAPED_REQUEST: &str = "The interviewer cannot read a request with quotes, backslashes or line breaks yet. Rephrase it, or put [skip-interview] in front to approve it as typed.";
pub const STILL_INTERVIEWING: &str =
    "The interviewer is still drafting the task; send this once it returns.";
pub const BOARD_POLL: Duration = Duration::from_secs(2);
pub const TERMINAL_STATES: [&str; 4] = ["done", "failed", "budget_exhausted", "cancelled"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stage {
    Preparing,
    Interviewing,
    Deciding,
    Editing,
    Starting,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pending {
    pub stage: Stage,
    pub request: String,
    pub run_id: String,
    pub terms: String,
    pub proposal: String,
    pub edit: String,
    pub cancelled: bool,
    pub approved: Option<String>,
    pub skip_interview: bool,
    pub escaped: bool,
}

pub fn needs_escape(text: &str) -> bool {
    serde_json::to_string(text).is_ok_and(|json| json.contains('\\'))
}

#[derive(Debug, Clone, PartialEq)]
pub struct Board {
    pub run_id: String,
    pub goal: String,
    pub snapshot: Option<Value>,
    pub polled_at: Option<Instant>,
    pub polling: bool,
    pub interviewing: bool,
}

impl Pending {
    pub fn shows_dialog(&self) -> bool {
        matches!(self.stage, Stage::Deciding | Stage::Editing)
    }
}

impl Board {
    pub fn state(&self) -> Option<&str> {
        self.snapshot.as_ref()?.get("state")?.as_str()
    }

    pub fn finished(&self) -> bool {
        !self.interviewing && self.state().is_some_and(|s| TERMINAL_STATES.contains(&s))
    }
}

fn say(state: &mut UiState, kind: CellKind, text: &str) -> Vec<Effect> {
    state.transcript.push(kind, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn failed(state: &mut UiState, err: &str) -> Vec<Effect> {
    if state.teamwork.take().is_some() {
        state.teamwork_board = None;
    }
    say(
        state,
        CellKind::ResultDanger,
        &format!("/teamwork failed: {err}"),
    )
}

fn ended(state: &mut UiState, what: &str, id: &str) -> Vec<Effect> {
    if state.teamwork.take().is_some() {
        state.teamwork_board = None;
    }
    let root = state
        .state_root
        .as_ref()
        .map(|p| p.display().to_string())
        .unwrap_or_else(|| "<state root>".into());
    say(
        state,
        CellKind::CommandResult,
        &format!(
            "{what} Nothing was started. Any interview spend is recorded in {root}/teamwork/{id}/budget.jsonl."
        ),
    )
}

pub fn drafting(state: &UiState) -> bool {
    state
        .teamwork
        .as_ref()
        .is_some_and(|p| matches!(p.stage, Stage::Preparing | Stage::Interviewing))
}

pub fn busy_run(state: &UiState) -> Option<String> {
    if let Some(p) = &state.teamwork {
        return Some(p.run_id.clone());
    }
    state
        .teamwork_board
        .as_ref()
        .filter(|b| !b.finished())
        .map(|b| b.run_id.clone())
}

pub fn begin(state: &mut UiState, args: &str) -> Vec<Effect> {
    if state.preview & preview::TEAMWORK == 0 {
        return say(
            state,
            CellKind::ResultDanger,
            crate::commands::teamwork::PREVIEW_OFF,
        );
    }
    if args.trim_matches([' ', '\t', '\r', '\n']).is_empty() {
        return say(
            state,
            CellKind::CommandResult,
            crate::commands::teamwork::USAGE,
        );
    }
    if let Some(id) = busy_run(state) {
        return say(
            state,
            CellKind::ResultWarn,
            &format!("Teamwork run {id} is still running. Check it with /teamwork status."),
        );
    }
    state.teamwork_board = None;
    state.teamwork = Some(Pending {
        stage: Stage::Preparing,
        request: args.to_string(),
        run_id: String::new(),
        terms: String::new(),
        proposal: String::new(),
        edit: String::new(),
        cancelled: false,
        approved: None,
        skip_interview: false,
        escaped: needs_escape(args),
    });
    let mut fx = say(state, CellKind::CommandResult, PREPARING);
    fx.push(ask(
        Purpose::TeamworkPrepared,
        Slot::TeamworkPrepare,
        json!({ "request": args }).to_string(),
    ));
    fx
}

pub fn prepared(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    let json = match outcome {
        Ok(json) => json,
        Err(err) => return failed(state, &err),
    };
    let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
    let Some(run_id) = v["run_id"].as_str().map(str::to_string) else {
        return failed(state, "InvalidResponse");
    };
    let Some(p) = &mut state.teamwork else {
        return Vec::new();
    };
    p.run_id = run_id.clone();
    p.terms = v["terms"].as_str().unwrap_or("").to_string();
    if let Some(request) = v["request"].as_str() {
        p.request = request.to_string();
    }
    p.skip_interview = v["skip_interview"].as_bool().unwrap_or(false);
    if p.escaped && !p.skip_interview {
        p.stage = Stage::Deciding;
        state.transcript.push(CellKind::ResultWarn, ESCAPED_REQUEST);
        return decide(state, "reject", None);
    }
    p.stage = Stage::Interviewing;
    let goal = p.request.clone();
    state.teamwork_board = Some(Board {
        run_id: run_id.clone(),
        goal,
        snapshot: None,
        polled_at: None,
        polling: false,
        interviewing: true,
    });
    vec![
        Effect::Kernel(Ask::TeamworkInterview(
            json!({ "run_id": run_id }).to_string(),
        )),
        Effect::Redraw,
    ]
}

pub fn interview_started(state: &mut UiState, outcome: Result<(), String>) -> Vec<Effect> {
    match outcome {
        Ok(()) => Vec::new(),
        Err(err) => failed(state, &err),
    }
}

fn decide(state: &mut UiState, decision: &str, text: Option<String>) -> Vec<Effect> {
    let Some(p) = &mut state.teamwork else {
        return Vec::new();
    };
    p.stage = Stage::Starting;
    let approve = decision == "approve";
    let text = match text {
        Some(text) => Some(text),
        None if approve && p.skip_interview && p.escaped => Some(p.request.clone()),
        None => None,
    };
    p.approved = approve.then(|| text.clone().unwrap_or(p.proposal.clone()));
    let mut request = json!({
        "run_id": p.run_id,
        "decision": decision,
    });
    if let Some(text) = text.filter(|_| approve) {
        request["text"] = Value::String(text);
    }
    let request = request.to_string();
    vec![
        ask(Purpose::TeamworkStarted, Slot::TeamworkStart, request),
        Effect::Redraw,
    ]
}

pub fn interviewed(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    let Some(p) = &state.teamwork else {
        return Vec::new();
    };
    let cancelled = p.cancelled;
    let run_id = p.run_id.clone();
    if let Some(board) = &mut state.teamwork_board {
        board.interviewing = false;
    }
    let json = match outcome {
        Ok(json) => json,
        Err(err) => return failed(state, &err),
    };
    let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
    let id = v["run_id"].as_str().unwrap_or(&run_id).to_string();
    match v["outcome"].as_str().unwrap_or("") {
        "drafted" if cancelled => decide(state, "reject", None),
        "drafted" => {
            let Some(p) = &mut state.teamwork else {
                return Vec::new();
            };
            let proposal = if p.skip_interview {
                p.request.clone()
            } else {
                v["proposal"].as_str().unwrap_or("").to_string()
            };
            p.proposal = proposal.clone();
            p.stage = Stage::Deciding;
            let terms = p.terms.clone();
            state.teamwork_board = None;
            say(
                state,
                CellKind::CommandResult,
                &format!("Proposed task\n\n{proposal}\n\n{terms}"),
            )
        }
        "interview_failed" => ended(state, "The interviewer did not produce a draft.", &id),
        "budget_exhausted" => ended(state, "The budget ran out during the interview.", &id),
        "aborted" => ended(state, "The interview was cancelled.", &id),
        other => failed(state, other),
    }
}

pub fn started(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    let Some(p) = state.teamwork.clone() else {
        return Vec::new();
    };
    let json = match outcome {
        Ok(json) => json,
        Err(err) => return failed(state, &err),
    };
    let v: Value = serde_json::from_str(&json).unwrap_or(Value::Null);
    let id = v["run_id"].as_str().unwrap_or(&p.run_id).to_string();
    match v["outcome"].as_str().unwrap_or("") {
        "started" => {
            state.teamwork = None;
            state.teamwork_board = Some(Board {
                run_id: id.clone(),
                goal: p.approved.unwrap_or(p.proposal),
                snapshot: None,
                polled_at: None,
                polling: false,
                interviewing: false,
            });
            say(
                state,
                CellKind::CommandResult,
                &format!(
                    "Teamwork run {id} has started in the background. Ask about its progress at any time: /teamwork status"
                ),
            )
        }
        "rejected" if p.cancelled => ended(state, "The interview was cancelled.", &id),
        "rejected" => ended(state, "Rejected.", &id),
        other => failed(state, other),
    }
}

pub fn key(state: &mut UiState, key: KeyEvent) -> Option<Vec<Effect>> {
    let p = state.teamwork.as_mut()?;
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    match p.stage {
        Stage::Deciding => Some(match key.code {
            KeyCode::Char('c') if ctrl => decide(state, "reject", None),
            KeyCode::Esc => decide(state, "reject", None),
            KeyCode::Char('y' | 'Y') => decide(state, "approve", None),
            KeyCode::Char('n' | 'N') => decide(state, "reject", None),
            KeyCode::Char('e' | 'E') => {
                p.stage = Stage::Editing;
                p.edit.clear();
                vec![Effect::Redraw]
            }
            _ => Vec::new(),
        }),
        Stage::Editing => Some(match key.code {
            KeyCode::Char('c') if ctrl => decide(state, "reject", None),
            KeyCode::Esc => {
                p.stage = Stage::Deciding;
                vec![Effect::Redraw]
            }
            KeyCode::Enter if p.edit.trim_matches([' ', '\t', '\r', '\n']).is_empty() => {
                p.stage = Stage::Deciding;
                vec![Effect::Redraw]
            }
            KeyCode::Enter => {
                let text = p.edit.clone();
                decide(state, "approve", Some(text))
            }
            KeyCode::Backspace => {
                p.edit.pop();
                vec![Effect::Redraw]
            }
            KeyCode::Char(c) if !ctrl => {
                p.edit.push(c);
                vec![Effect::Redraw]
            }
            _ => Vec::new(),
        }),
        Stage::Preparing | Stage::Interviewing if ctrl && key.code == KeyCode::Char('c') => {
            if p.cancelled {
                return None;
            }
            p.cancelled = true;
            Some(say(state, CellKind::ResultWarn, CANCEL_PENDING))
        }
        Stage::Starting => Some(Vec::new()),
        _ => None,
    }
}

pub fn paste(state: &mut UiState, text: &str) -> bool {
    let Some(p) = &mut state.teamwork else {
        return false;
    };
    match p.stage {
        Stage::Editing => {
            p.edit.push_str(&text.replace(['\r', '\n'], " "));
            true
        }
        Stage::Deciding | Stage::Starting => true,
        _ => false,
    }
}

pub fn tick(state: &mut UiState) -> Vec<Effect> {
    let now = state.clock;
    let Some(board) = &mut state.teamwork_board else {
        return Vec::new();
    };
    if board.polling || board.finished() {
        return Vec::new();
    }
    if board
        .polled_at
        .is_some_and(|at| now.saturating_duration_since(at) < BOARD_POLL)
    {
        return Vec::new();
    }
    board.polling = true;
    board.polled_at = Some(now);
    vec![ask(
        Purpose::TeamworkBoard,
        Slot::TeamworkSnapshot,
        json!({ "run_id": board.run_id }).to_string(),
    )]
}

pub fn board_polled(state: &mut UiState, outcome: Result<String, String>) -> Vec<Effect> {
    let Some(board) = &mut state.teamwork_board else {
        return Vec::new();
    };
    board.polling = false;
    match outcome
        .ok()
        .and_then(|j| serde_json::from_str::<Value>(&j).ok())
    {
        Some(v) => {
            board.snapshot = Some(v);
            vec![Effect::Redraw]
        }
        None => Vec::new(),
    }
}

pub fn board_status(state: &mut UiState) -> Option<Vec<Effect>> {
    let board = state.teamwork_board.as_ref()?;
    board.snapshot.as_ref()?;
    let text = crate::view::teamwork::board_text(board);
    Some(say(state, CellKind::CommandResult, &text))
}

pub fn exit_note(state: &UiState) -> Option<String> {
    let board = state.teamwork_board.as_ref()?;
    if board.interviewing || board.finished() {
        return None;
    }
    let id = &board.run_id;
    Some(format!(
        "Teamwork run {id} was cancelled with this session. Continue it with: metacodes --preview teamwork resume {id} --approve (under the same permission mode and sandbox settings)\n"
    ))
}
