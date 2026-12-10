use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports;
use crate::app::reports::Purpose;
use crate::kernel::Slot;

pub const COMMAND: Command = Command {
    name: "status",
    description: "Show the model, route, credential and context in use",
    takes_args: false,
    run,
    during_reply: super::now,
};

pub fn request() -> Effect {
    reports::ask(Purpose::Status, Slot::Describe, "{}".into())
}

fn run(_state: &mut UiState, _args: &str) -> Vec<Effect> {
    vec![request()]
}
