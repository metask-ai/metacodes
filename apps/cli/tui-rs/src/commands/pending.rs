use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports::KG_PENDING;
use crate::transcript::CellKind;

pub const FEEDBACK: Command = Command {
    name: "feedback",
    description: "Send us a suggestion",
    takes_args: true,
    run: feedback,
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

fn say(state: &mut UiState, text: &str) -> Vec<Effect> {
    state.transcript.push(CellKind::CommandResult, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn feedback(state: &mut UiState, _args: &str) -> Vec<Effect> {
    say(state, &format!("/feedback {KG_PENDING}"))
}

fn bug(state: &mut UiState, _args: &str) -> Vec<Effect> {
    say(state, &format!("/bug {KG_PENDING}"))
}

fn models(state: &mut UiState, _args: &str) -> Vec<Effect> {
    say(state, NO_KEY_LIST)
}
