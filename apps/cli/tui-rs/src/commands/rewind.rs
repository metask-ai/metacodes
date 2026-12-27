use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "rewind",
    description: "Move your unanswered messages back to the input box; answered turns stay",
    takes_args: false,
    run,
    during_reply: super::after_reply,
};

fn run(_state: &mut UiState, _args: &str) -> Vec<Effect> {
    vec![Effect::Kernel(crate::app::calls::Ask::Rewind)]
}
