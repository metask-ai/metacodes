use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::login::LoginParse;
use crate::app::login::USAGE;
use crate::app::login::parse_args;
use crate::app::login::ssh_session;
use crate::app::metask::MetaskArgs;
use crate::app::reports;
use crate::app::reports::Purpose;
use crate::kernel::Slot;
use crate::transcript::CellKind;

pub const COMMAND: Command = Command {
    name: "login",
    description: "Sign in to Metask, or to a provider: /login <provider>",
    takes_args: true,
    run,
    during_reply: super::after_reply,
};

fn say(state: &mut UiState, kind: CellKind, text: &str) -> Vec<Effect> {
    state.transcript.push(kind, text);
    state.transcript.scroll_to_bottom();
    vec![Effect::Redraw]
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    let parsed = match parse_args(args) {
        LoginParse::Usage => return say(state, CellKind::CommandResult, USAGE),
        LoginParse::Unknown(arg) => {
            say(
                state,
                CellKind::ResultDanger,
                &format!("Unknown /login argument '{arg}'"),
            );
            return say(state, CellKind::CommandResult, USAGE);
        }
        LoginParse::Ok(parsed) => parsed,
    };
    let metask = match parsed.provider.as_deref() {
        None => !parsed.device_code && parsed.client_id.is_none(),
        Some(name) => (name == "metask" || name == "anthropic") && parsed.client_id.is_none(),
    };
    if metask {
        let args = MetaskArgs {
            open_browser: parsed.open_browser,
            device_code: parsed.provider.is_some(),
            over_ssh: parsed.provider.is_none() && parsed.open_browser && ssh_session(),
            reauth: parsed.reauth,
        };
        return vec![reports::ask(
            Purpose::MetaskStatus(args),
            Slot::AuthStatus,
            String::new(),
        )];
    }
    if parsed.reauth {
        return say(
            state,
            CellKind::ResultDanger,
            "--reauth goes with the Metask sign-in: /login --reauth, or /login metask --reauth",
        );
    }
    vec![reports::ask(
        Purpose::LoginProviders(parsed),
        Slot::AuthStatus,
        String::new(),
    )]
}
