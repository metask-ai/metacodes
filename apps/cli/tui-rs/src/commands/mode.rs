use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::app::calls::Ask;
use crate::permission_mode;
use crate::permission_mode::Mode;
use crate::transcript::CellKind;

pub const COMMAND: Command = Command {
    name: "mode",
    description: "Show or set the permission mode; /mode and a space lists the five modes",
    takes_args: true,
    run,
    during_reply: super::now,
};

fn disabled_by_settings(state: &UiState, mode: &Mode) -> Option<&'static str> {
    let bypass_off = || permission_mode::find("bypassPermissions").and_then(|m| m.disabled_by);
    match mode.canonical {
        "bypassPermissions" | "auto" if state.info.bypass_disabled => bypass_off(),
        "auto" if state.info.auto_disabled => mode.disabled_by,
        _ => None,
    }
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    if args.is_empty() {
        return vec![Effect::Kernel(Ask::Mode(None))];
    }
    match permission_mode::parse_input(args) {
        Some(mode) => match disabled_by_settings(state, mode) {
            Some(setting) => {
                state.transcript.push(
                    CellKind::ResultDanger,
                    &format!(
                        "Permission mode not changed: {} is disabled by settings ({setting})",
                        mode.title()
                    ),
                );
                vec![Effect::Redraw]
            }
            None => vec![Effect::Kernel(Ask::Mode(Some(mode.canonical.to_string())))],
        },
        None => {
            state.push_result(&permission_mode::unknown());
            vec![Effect::Redraw]
        }
    }
}
