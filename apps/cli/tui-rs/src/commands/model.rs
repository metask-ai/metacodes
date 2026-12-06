use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "model",
    description: "Choose the model",
    takes_args: true,
    run,
};

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    crate::app::open_picker(state, args)
}
