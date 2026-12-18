use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::reports;
use crate::app::reports::Purpose;
use crate::kernel::Slot;
use crate::transcript::CellKind;

pub const COMMAND: Command = Command {
    name: "logout",
    description: "Sign out of Metask, or forget a provider's key",
    takes_args: true,
    run,
    during_reply: super::after_reply,
};

pub const USAGE: &str = "Usage: /logout [<provider>]";

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    if args.is_empty() {
        let request = serde_json::json!({ "provider": "metask" }).to_string();
        return vec![reports::ask(Purpose::Logout, Slot::AuthLogout, request)];
    }
    if args.contains(super::NAME_END) || args.starts_with('-') {
        state.transcript.push(CellKind::CommandResult, USAGE);
        state.transcript.scroll_to_bottom();
        return vec![Effect::Redraw];
    }
    vec![reports::ask(
        Purpose::LogoutResolve(args.to_string()),
        Slot::AuthStatus,
        String::new(),
    )]
}
