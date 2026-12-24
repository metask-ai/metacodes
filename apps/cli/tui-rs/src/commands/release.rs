use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "release",
    description: "Release this session so another app can continue it",
    takes_args: false,
    run,
    during_reply: super::now,
};

fn run(state: &mut UiState, _args: &str) -> Vec<Effect> {
    crate::app::attach::release(state)
}
