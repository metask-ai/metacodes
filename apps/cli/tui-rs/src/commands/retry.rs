use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "retry",
    description: "Resend the last message",
    takes_args: false,
    run,
};

fn run(_state: &mut UiState, _args: &str) -> Vec<Effect> {
    vec![Effect::Kernel(crate::app::calls::Ask::Retry)]
}
