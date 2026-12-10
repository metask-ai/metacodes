use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::help::HelpDialog;

pub const COMMAND: Command = Command {
    name: "help",
    description: "Show help and available commands",
    takes_args: false,
    run,
    during_reply: super::now,
};

fn run(state: &mut UiState, _args: &str) -> Vec<Effect> {
    state.help_dialog = Some(HelpDialog::new(state.preview));
    vec![Effect::Redraw]
}
