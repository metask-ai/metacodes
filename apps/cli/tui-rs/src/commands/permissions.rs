use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "permissions",
    description: "Show permission rules and mode",
    takes_args: false,
    run,
    during_reply: super::now,
};

fn run(state: &mut UiState, _args: &str) -> Vec<Effect> {
    let text = crate::app::settings::permissions_report(
        &state.info.permission_mode,
        &state.permission_places,
        &state.session_rules,
        state.state_root.as_deref(),
    );
    state.push_result(&text);
    vec![Effect::Redraw]
}
