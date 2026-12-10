use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "model",
    description: "Choose the model",
    takes_args: true,
    run,
    during_reply: super::next_turn,
};

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    let fx = crate::app::open_picker(state, args);
    if let Some(picker) = &mut state.picker {
        picker.receipt_on_cancel = true;
    }
    fx
}
