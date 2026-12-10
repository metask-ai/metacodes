use super::Command;
use crate::app::Effect;
use crate::app::UiState;
use crate::kernel::Kernel;
use crate::term::newline::Newline;

pub const COMMAND: Command = Command {
    name: "terminal-setup",
    description: "Make Shift+Enter insert a newline in this terminal",
    takes_args: true,
    run,
    during_reply: super::now,
};

pub const USAGE: &str = "Usage: /terminal-setup [restore | status]";

pub fn flags(args: &str) -> Option<Vec<String>> {
    match args {
        "" => Some(Vec::new()),
        "restore" | "--restore" => Some(vec!["--restore".into()]),
        "status" | "--dry-run" => Some(vec!["--dry-run".into()]),
        _ => None,
    }
}

fn run(state: &mut UiState, args: &str) -> Vec<Effect> {
    match flags(args) {
        Some(flags) => vec![Effect::TerminalSetup(flags)],
        None => {
            state.push_result(USAGE);
            vec![Effect::Redraw]
        }
    }
}

pub const NEWLINE_STATE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

pub fn newline_state<K: Kernel + ?Sized>(
    kernel: &mut K,
    state_root: Option<&std::path::Path>,
) -> Option<Newline> {
    let args = ["terminal-setup".to_string(), "--newline-state".to_string()];
    let answer =
        crate::kernel::cli_stdout(kernel, &args, state_root, NEWLINE_STATE_TIMEOUT).ok()?;
    Newline::parse(answer.trim())
}

pub const CLI_RESTORE: &str = "metacodes terminal-setup --restore";
pub const TUI_RESTORE: &str = "/terminal-setup restore (or metacodes terminal-setup --restore)";

pub fn adapt(report: &str, keyboard_protocol: bool) -> String {
    let first = report.lines().next().unwrap_or("");
    if keyboard_protocol
        && let Some(name) = first
            .strip_prefix("Terminal: ")
            .and_then(|r| r.strip_suffix(". metacodes has no setup for it."))
    {
        let name = if name == "not recognized (TERM_PROGRAM is not set)" {
            "not named (TERM_PROGRAM is not set)"
        } else {
            name
        };
        return format!(
            "Terminal: {name}. metacodes turns its keyboard protocol on for this terminal, so Shift+Enter already inserts a newline. Nothing to set up.\n"
        );
    }
    if report.contains(TUI_RESTORE) {
        return report.to_string();
    }
    report.replace(CLI_RESTORE, TUI_RESTORE)
}
