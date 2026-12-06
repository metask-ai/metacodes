use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "goal",
    description: "View or manage the session goal",
    takes_args: true,
    run,
};

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    crate::app::goal::command(state, args)
}
