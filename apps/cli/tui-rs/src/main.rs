use std::process::ExitCode;

use metacodes_tui::entry::LaunchHandoff;
use metacodes_tui::entry::run_os_args;

fn main() -> ExitCode {
    let handoff = LaunchHandoff {
        invoked_command: std::env::var_os(metacodes_tui::kernel::INVOKED_COMMAND_ENV)
            .and_then(|value| value.into_string().ok()),
        newline: metacodes_tui::term::newline::take_from_process(),
        recovered: metacodes_tui::app::startup::take_recovered_from_process(),
        sessions_root: metacodes_tui::app::startup::take_sessions_root_from_process(),
        sandbox_unused: metacodes_tui::app::startup::take_sandbox_unused_from_process(),
    };
    let code = run_os_args(std::env::args_os().skip(1).collect(), handoff);
    ExitCode::from(u8::try_from(code).unwrap_or(1))
}
