use super::Command;
use crate::app::Effect;
use crate::app::UiState;

pub const COMMAND: Command = Command {
    name: "clear",
    description: "Start a new session with empty context",
    takes_args: false,
    run,
    during_reply: super::after_reply,
};

fn run(state: &mut UiState, _args: &str) -> Vec<Effect> {
    state.transcript.clear();
    state.tool_cells.clear();
    state.segment_cell = None;
    state.goal_status = None;
    state.loop_remaining = None;
    state.push_banner();
    state.echo_user("/clear");
    let mut fx = crate::app::feedback::new_session(state);
    fx.extend([Effect::NewSession, Effect::ClearAndRedraw]);
    fx
}
