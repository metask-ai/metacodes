use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::feedback;
use crate::transcript::CellKind;
use crate::zig_interface::CHOICE_ENV;
use crate::zig_interface::ZIG_CHOICE;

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

pub const BTW: Command = Command {
    name: "btw",
    description: "Ask a side question without adding it to the conversation",
    takes_args: true,
    run: btw,
};

pub const RECAP: Command = Command {
    name: "recap",
    description: "Summarize this session in one line",
    takes_args: true,
    run: recap,
};

pub fn zig_only(command: &str) -> String {
    format!(
        "/{command} is not available in this interface yet; {CHOICE_ENV}={ZIG_CHOICE} (or --zig-tui) has it."
    )
}

pub const NO_KEY_LIST: &str = "/models chooses one of the Metask account's API keys, and this session has no account key list. Use /model (or Ctrl+O) to choose a provider, model, and channel.";

fn say(state: &mut UiState, text: &str) -> Vec<Effect> {
    state.transcript.push(CellKind::CommandResult, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn suggestion(state: &mut UiState, args: &str) -> Vec<Effect> {
    feedback::start(state, feedback::Kind::Suggestion, args)
}

fn bug(state: &mut UiState, args: &str) -> Vec<Effect> {
    feedback::start(state, feedback::Kind::Bug, args)
}

fn btw(state: &mut UiState, _args: &str) -> Vec<Effect> {
    say(state, &zig_only("btw"))
}

fn recap(state: &mut UiState, _args: &str) -> Vec<Effect> {
    say(state, &zig_only("recap"))
}

fn models(state: &mut UiState, _args: &str) -> Vec<Effect> {
    say(state, NO_KEY_LIST)
}
