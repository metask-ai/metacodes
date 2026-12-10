use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports;
use crate::app::reports::Purpose;
use crate::app::skills;
use crate::kernel::Slot;

pub const COMMAND: Command = Command {
    name: "skills",
    description: "List available skills",
    takes_args: false,
    run,
    during_reply: super::now,
};

fn run(state: &mut UiState, _args: &str) -> Vec<Effect> {
    let home = crate::kernel::home_dir();
    match skills::catalog_request(
        &state.info.cwd,
        home.as_deref(),
        state.state_root.as_deref(),
    ) {
        Some(request) => vec![reports::ask(
            Purpose::SkillCatalog,
            Slot::SkillCatalog,
            request,
        )],
        None => {
            state.skills_dialog = Some(skills::SkillsDialog::new(None, Vec::new()));
            vec![Effect::Redraw]
        }
    }
}
