use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::calls::Ask;
use crate::app::reports;

pub const COMMAND: Command = Command {
    name: "mode",
    description: "Show or set the permission mode: /mode [name]",
    takes_args: true,
    run,
    during_reply: super::now,
};

pub const UNKNOWN: &str =
    "unknown mode (try: default, acceptEdits, auto, dontAsk, bypassPermissions)";

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    if args.is_empty() {
        return vec![Effect::Kernel(Ask::Mode(None))];
    }
    match reports::parse_mode(args) {
        Some(mode) => vec![Effect::Kernel(Ask::Mode(Some(mode.to_string())))],
        None => {
            state.push_result(UNKNOWN);
            vec![Effect::Redraw]
        }
    }
}
