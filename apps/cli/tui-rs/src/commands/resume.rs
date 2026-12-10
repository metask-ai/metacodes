use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "resume",
    description: "Resume a previous session",
    takes_args: true,
    run,
    during_reply: super::now_without_args,
};

fn run(_state: &mut UiState, args: &str) -> Vec<Effect> {
    vec![Effect::Kernel(crate::app::calls::Ask::Sessions(
        args.to_string(),
    ))]
}
