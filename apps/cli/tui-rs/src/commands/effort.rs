use super::Command;
use super::DuringReply;
use crate::app::Effect;
use crate::app::EffortSetting;
use crate::app::PendingEffort;
use crate::app::UiState;
use crate::app::model_picker;
use crate::app::reports;
use crate::transcript::CellKind;

pub const COMMAND: Command = Command {
    name: "effort",
    description: "Show or set reasoning effort",
    takes_args: true,
    run,
    during_reply,
};

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    if args.is_empty() {
        let current = match state.effort.as_deref() {
            Some(value) => state
                .current_effort_control()
                .map(|spec| model_picker::control_value_label(spec, value).to_string())
                .unwrap_or_else(|| value.to_string()),
            None => "not set (the route's default)".to_string(),
        };
        state.push_result(&format!(
            "Current reasoning effort: {current}\n{}",
            reports::effort_choices_for(state)
        ));
        return vec![Effect::Redraw];
    }
    if state.is_generating() {
        let raw = args.trim();
        state.pending_effort = Some(PendingEffort::Queued(raw.to_string()));
        state.transcript.push(
            CellKind::Notice,
            &format!("→ reasoning effort {raw} once this reply finishes"),
        );
        state.transcript.scroll_to_bottom();
        return vec![Effect::Redraw];
    }
    apply(state, args, false)
}

pub fn apply(state: &mut UiState, args: &str, deferred: bool) -> Vec<Effect> {
    if args.trim().eq_ignore_ascii_case("default") {
        return vec![reports::effort_request(None)];
    }
    if state.effort_levels.as_ref().is_some_and(|l| l.is_empty()) {
        state.transcript.push(
            CellKind::ResultDanger,
            "/effort failed: the current model takes no reasoning level to choose",
        );
        state.transcript.scroll_to_bottom();
        return vec![Effect::Redraw];
    }
    let Some(setting) = reports::parse_effort_for(state, args) else {
        let msg = if reports::is_known_effort_token(args) {
            format!("/effort failed: '{args}' is not supported by the current model")
        } else if deferred {
            format!("/effort failed: invalid effort '{args}'")
        } else {
            format!("invalid effort '{args}'")
        };
        state.transcript.push(CellKind::ResultDanger, &msg);
        state.push_result(&reports::effort_choices_for(state));
        state.transcript.scroll_to_bottom();
        return vec![Effect::Redraw];
    };
    match setting {
        EffortSetting::Default => vec![reports::effort_request(None)],
        EffortSetting::Level(effort) => vec![reports::effort_request(Some(&effort))],
    }
}

fn during_reply(args: &str) -> DuringReply {
    if args.is_empty() {
        DuringReply::Now
    } else {
        DuringReply::NextTurn
    }
}
