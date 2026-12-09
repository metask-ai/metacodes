use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports;
use crate::app::reports::Purpose;
use crate::kernel::Slot;
use crate::transcript::CellKind;

pub const COMMAND: Command = Command {
    name: "effort",
    description: "Show or set reasoning effort",
    takes_args: true,
    run,
};

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    let levels = reports::effort_levels(state);
    if args.is_empty() {
        let current = state
            .effort
            .clone()
            .unwrap_or_else(|| "not set (the route's default)".to_string());
        state.push_result(&format!(
            "Current reasoning effort: {current}\n{}",
            reports::effort_choices(&levels)
        ));
        return vec![Effect::Redraw];
    }
    let Some(effort) = reports::parse_effort(args) else {
        state
            .transcript
            .push(CellKind::ResultDanger, &format!("invalid effort '{args}'"));
        state.push_result(&reports::effort_choices(&levels));
        return vec![Effect::Redraw];
    };
    if state.effort_levels.as_ref().is_some_and(|l| l.is_empty()) {
        state.transcript.push(
            CellKind::ResultDanger,
            "/effort failed: the current model takes no reasoning level to choose",
        );
        return vec![Effect::Redraw];
    }
    let request = serde_json::json!({ "reasoning_effort": effort }).to_string();
    vec![reports::ask(
        Purpose::Effort(Some(effort.to_string())),
        Slot::SetReasoningEffort,
        request,
    )]
}
