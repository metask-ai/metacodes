use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::feedback;

pub const FEEDBACK: Command = Command {
    name: "feedback",
    description: "Send us a suggestion, optionally with this session attached",
    takes_args: true,
    run: suggestion,
    during_reply: super::after_reply,
};

pub const BUG: Command = Command {
    name: "bug",
    description: "Report a bug, optionally with this session attached",
    takes_args: true,
    run: bug,
    during_reply: super::after_reply,
};

fn suggestion(state: &mut UiState, args: &str) -> Vec<Effect> {
    feedback::start(state, feedback::Kind::Suggestion, args)
}

fn bug(state: &mut UiState, args: &str) -> Vec<Effect> {
    feedback::start(state, feedback::Kind::Bug, args)
}
