use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "exit",
    description: "Exit metacodes",
    takes_args: false,
    run,
};

fn run(state: &mut UiState, _args: &str) -> Vec<Effect> {
    state.push_result("Goodbye!");
    vec![Effect::Quit]
}
