use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::calls::Ask;
use crate::app::reports;
use crate::transcript::CellKind;

pub const COMMAND: Command = Command {
    name: "mode",
    description: "Show or set the permission mode: /mode [name]",
    takes_args: true,
    run,
    during_reply: super::now,
};

fn disabled_by_settings(state: &UiState, mode: &str) -> Option<&'static str> {
    match mode {
        "bypassPermissions" if state.info.bypass_disabled => {
            Some("bypassPermissions is disabled by settings")
        }
        "auto" if state.info.auto_disabled => Some("auto mode is disabled by settings"),
        _ => None,
    }
}

pub const UNKNOWN: &str =
    "unknown mode (try: default, acceptEdits, auto, dontAsk, bypassPermissions)";

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    if args.is_empty() {
        return vec![Effect::Kernel(Ask::Mode(None))];
    }
    match reports::parse_mode(args) {
        Some(mode) => match disabled_by_settings(state, mode) {
            Some(reason) => {
                state.transcript.push(
                    CellKind::ResultDanger,
                    &format!("Permission mode not changed: {reason}"),
                );
                vec![Effect::Redraw]
            }
            None => vec![Effect::Kernel(Ask::Mode(Some(mode.to_string())))],
        },
        None => {
            state.push_result(UNKNOWN);
            vec![Effect::Redraw]
        }
    }
}
