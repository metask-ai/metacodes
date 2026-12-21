use super::Command;
use super::DuringReply;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports;
use crate::app::reports::Purpose;
use crate::kernel::Slot;
use crate::transcript::CellKind;

pub const COMMAND: Command = Command {
    name: "teamwork",
    description: "Interview, approve and run a teamwork task (preview)",
    takes_args: true,
    run,
    during_reply,
};

pub const USAGE: &str = "Usage: /teamwork [skip-interview] [seats=<role>:<harness>[:<model>],...] <request>\n       /teamwork status [<run id>]";

pub const PREVIEW_OFF: &str = "/teamwork is a preview feature and it is off. Start metacodes with --preview=teamwork (or --preview), or set \"preview\": {\"teamwork\": true} in config.json.";

fn say(state: &mut UiState, kind: CellKind, text: &str) -> Vec<Effect> {
    state.transcript.push(kind, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Invocation<'a> {
    SessionStatus,
    RunStatus(&'a str),
    Request(&'a str),
}

pub fn parse(args: &str) -> Invocation<'_> {
    let named = match args.strip_prefix("status") {
        Some(rest) if rest.is_empty() || rest.starts_with(super::NAME_END) => {
            rest.trim_matches(super::NAME_END)
        }
        _ => return Invocation::Request(args),
    };
    if named.is_empty() {
        Invocation::SessionStatus
    } else if named.bytes().all(|b| b.is_ascii_graphic()) {
        Invocation::RunStatus(named)
    } else {
        Invocation::Request(args)
    }
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    match parse(args) {
        Invocation::SessionStatus => {
            if let Some(fx) = crate::app::teamwork::board_status(state) {
                return fx;
            }
            let Some(id) = state.teamwork_board.as_ref().map(|b| b.run_id.clone()) else {
                return say(
                    state,
                    CellKind::CommandResult,
                    &format!("No teamwork run in this session. {USAGE}"),
                );
            };
            status_ask(&id)
        }
        Invocation::RunStatus(id) => status_ask(id),
        Invocation::Request(request) => crate::app::teamwork::begin(state, request),
    }
}

fn status_ask(id: &str) -> Vec<Effect> {
    let request = serde_json::json!({ "run_id": id }).to_string();
    vec![reports::ask(
        Purpose::TeamworkStatus(id.to_string()),
        Slot::TeamworkSnapshot,
        request,
    )]
}

pub fn status_report(
    state: &mut UiState,
    id: &str,
    outcome: Result<String, String>,
) -> Vec<Effect> {
    match outcome {
        Ok(json) => say(state, CellKind::CommandResult, json.trim_end()),
        Err(err) if err.contains("invalid_run_id") => say(
            state,
            CellKind::ResultDanger,
            &format!("Invalid run id: {id}"),
        ),
        Err(err) => say(
            state,
            CellKind::ResultDanger,
            &format!("/teamwork status {id}: {err}"),
        ),
    }
}

fn during_reply(args: &str) -> DuringReply {
    match parse(args) {
        Invocation::SessionStatus | Invocation::RunStatus(_) => DuringReply::Now,
        Invocation::Request("") => DuringReply::Now,
        Invocation::Request(_) => DuringReply::AfterReply,
    }
}
