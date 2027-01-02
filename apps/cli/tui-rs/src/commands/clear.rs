use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::load_failure::Start;
use crate::transcript::CellKind;

pub const COMMAND: Command = Command {
    name: "clear",
    description: "Start a new session with empty context",
    takes_args: false,
    run,
    during_reply: super::after_reply,
};

fn run(_state: &mut UiState, _args: &str) -> Vec<Effect> {
    vec![Effect::NewSession]
}

pub fn answered(state: &mut UiState, answer: Result<(), String>) -> Vec<Effect> {
    match answer {
        Ok(()) => started(state),
        Err(err) => {
            state
                .transcript
                .push(CellKind::ResultDanger, &format!("/clear failed: {err}"));
            state.transcript.scroll_to_bottom();
            if state.start.choosing() {
                return crate::app::sessions::choose_again();
            }
            vec![Effect::Redraw]
        }
    }
}

fn started(state: &mut UiState) -> Vec<Effect> {
    state.transcript.clear();
    state.tool_cells.clear();
    state.segment_cell = None;
    state.continue_cell = None;
    state.discarded_segment = false;
    state.wait_status = None;
    state.last_wait_seq = 0;
    state.model_error = None;
    state.goal_status = None;
    state.session_title = None;
    state.share.on_screen = None;
    state.auto_title_pending = false;
    state.auto_title_armed_at = None;
    state.auto_title_polled_at = None;
    state.auto_title_ever_armed = false;
    state.loop_remaining = None;
    crate::app::attach::leave_wakeups(state);
    state.session_epoch = state.session_epoch.wrapping_add(1);
    state.context_tokens = 0;
    state.usage = crate::kernel::event::Usage::default();
    state.tasks.clear();
    state.agents.clear();
    state.switcher = crate::app::agents::AgentSwitcher::default();
    state.push_banner();
    let prev_start = std::mem::take(&mut state.start);
    if prev_start == Start::Settled {
        state.warning_after_resume = None;
        state.echo_user("/clear");
    } else {
        state
            .transcript
            .push(CellKind::ResultDim, crate::app::sessions::NEW_SESSION);
        if let Some(text) = state.warning_after_resume.take() {
            state.transcript.push(CellKind::ResultWarn, &text);
        }
    }
    crate::app::attach::left_for_new_session(state);
    let mut fx = crate::app::feedback::new_session(state);
    fx.push(Effect::ClearAndRedraw);
    fx
}
