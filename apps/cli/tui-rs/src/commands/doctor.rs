use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports;

pub const COMMAND: Command = Command {
    name: "doctor",
    description: "Diagnose the installation and configuration",
    takes_args: false,
    run,
    during_reply: super::now,
};

fn run(state: &mut UiState, _args: &str) -> Vec<Effect> {
    reports::doctor_report(state).push(state)
}
