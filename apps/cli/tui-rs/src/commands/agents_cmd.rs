use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports;
use crate::app::reports::Purpose;
use crate::kernel::Slot;

pub const COMMAND: Command = Command {
    name: "agents",
    description: "List available subagents",
    takes_args: false,
    run,
    during_reply: super::now,
};

fn run(state: &mut UiState, _args: &str) -> Vec<Effect> {
    let request = serde_json::json!({ "workspace_root": state.info.cwd }).to_string();
    vec![reports::ask(Purpose::Agents, Slot::Agents, request)]
}
