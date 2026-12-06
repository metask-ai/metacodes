use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "terminal-setup",
    description: "Make Shift+Enter insert a newline in this terminal",
    takes_args: true,
    run,
};

pub const USAGE: &str = "Usage: /terminal-setup [restore | status]";

pub fn flags(args: &str) -> Option<Vec<String>> {
    match args {
        "" => Some(Vec::new()),
        "restore" | "--restore" => Some(vec!["--restore".into()]),
        "status" | "--dry-run" => Some(vec!["--dry-run".into()]),
        _ => None,
    }
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    match flags(args) {
        Some(flags) => vec![Effect::TerminalSetup(flags)],
        None => {
            state.push_result(USAGE);
            vec![Effect::Redraw]
        }
    }
}
