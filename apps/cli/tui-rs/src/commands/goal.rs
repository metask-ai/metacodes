use super::Command;
use super::DuringReply;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "goal",
    description: "View or manage the session goal",
    takes_args: true,
    run,
    during_reply,
};

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    crate::app::goal::command(state, args)
}

fn during_reply(args: &str) -> DuringReply {
    use crate::app::goal::GoalCommand;
    match crate::app::goal::parse(args) {
        GoalCommand::Help | GoalCommand::Stop | GoalCommand::Invalid => DuringReply::Now,
        _ => DuringReply::AfterReply,
    }
}
