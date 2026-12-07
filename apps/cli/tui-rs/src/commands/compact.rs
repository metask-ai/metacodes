use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "compact",
    description: "Free up context by dropping the oldest messages",
    takes_args: false,
    run,
};

fn run(_state: &mut UiState, _args: &str) -> Vec<Effect> {
    vec![Effect::Kernel(crate::app::calls::Ask::Compact)]
}
