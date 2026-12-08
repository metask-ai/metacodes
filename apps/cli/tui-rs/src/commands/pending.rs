use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::feedback;
use crate::transcript::CellKind;

pub const FEEDBACK: Command = Command {
    name: "feedback",
    description: "Send us a suggestion, optionally with this session attached",
    takes_args: true,
    run: suggestion,
};

pub const BUG: Command = Command {
    name: "bug",
    description: "Report a bug, optionally with this session attached",
    takes_args: true,
    run: bug,
};

pub const MODELS: Command = Command {
    name: "models",
    description: "Choose the account API key for this session",
    takes_args: true,
    run: models,
};

pub const NO_KEY_LIST: &str = "/models chooses one of the Metask account's API keys, and this session has no account key list. Use /model (or Ctrl+O) to choose a provider, model, and channel.";

fn suggestion(state: &mut UiState, args: &str) -> Vec<Effect> {
    feedback::start(state, feedback::Kind::Suggestion, args)
}

fn bug(state: &mut UiState, args: &str) -> Vec<Effect> {
    feedback::start(state, feedback::Kind::Bug, args)
}

fn models(state: &mut UiState, _args: &str) -> Vec<Effect> {
    state.transcript.push(CellKind::CommandResult, NO_KEY_LIST);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}
