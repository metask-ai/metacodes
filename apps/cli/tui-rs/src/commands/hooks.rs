use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports;
use crate::app::reports::Purpose;
use crate::kernel::Slot;

pub const COMMAND: Command = Command {
    name: "hooks",
    description: "List hooks and hook configuration problems",
    takes_args: false,
    run,
    during_reply: super::now,
};

fn run(_state: &mut UiState, _args: &str) -> Vec<Effect> {
    vec![reports::ask(Purpose::Hooks, Slot::ReloadHooks, "{}".into())]
}
