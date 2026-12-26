use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "exit",
    description: "Exit metacodes",
    takes_args: false,
    run,
    during_reply: super::after_reply,
};

fn run(state: &mut UiState, _args: &str) -> Vec<Effect> {
    state.push_result(crate::l10n::cmd_exit_goodbye());
    vec![Effect::Quit]
}
