use super::Command;
use super::DuringReply;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "kg",
    description: "Knowledge graph: status, plan, sync",
    takes_args: true,
    run,
    during_reply,
};

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    crate::app::reports::kg_command(state, args)
}

fn during_reply(args: &str) -> DuringReply {
    if args.trim_matches(super::NAME_END) == "sync" {
        DuringReply::AfterReply
    } else {
        DuringReply::Now
    }
}
