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

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    if args == "status" || args.starts_with("status ") || args.starts_with("status\t") {
        let id = args["status".len()..].trim_matches([' ', '\t']);
        if id.is_empty() {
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
            return status_ask(&id);
        }
        return status_ask(id);
    }
    crate::app::teamwork::begin(state, args)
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
    let status = args == "status" || args.starts_with("status ") || args.starts_with("status\t");
    if status || args.is_empty() {
        DuringReply::Now
    } else {
        DuringReply::AfterReply
    }
}
