use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "transcript",
    description: "Browse the conversation (Ctrl+X Ctrl+O)",
    takes_args: false,
    run,
    during_reply: super::now,
};

fn run(state: &mut UiState, _args: &str) -> Vec<Effect> {
    crate::app::open_viewer(state, state.clock)
}
