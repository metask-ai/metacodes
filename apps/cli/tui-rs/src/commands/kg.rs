use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "kg",
    description: "Knowledge graph: status, memory, plan, cleanup",
    takes_args: true,
    run,
};

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    crate::app::reports::kg_command(state, args)
}
