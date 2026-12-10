use std::ffi::OsString;
use std::path::Path;
use std::path::PathBuf;
use std::process::Command;

use crate::kernel::CLI_PROGRAM;
use crate::kernel::INVOKED_COMMAND_ENV;
use crate::kernel::is_command_name;

pub const CHOICE_ENV: &str = "METACODES_TUI";
pub const ZIG_CHOICE: &str = "zig";
pub const UPDATE_CHECK_OFF_ENV: &str = "METACODES_NO_UPDATE_CHECK";
pub const TERMINAL_SETUP_OFFER_OFF_ENV: &str = "METACODES_NO_TERMINAL_SETUP_OFFER";
pub const ZIG_ONLY_ENVS: [&str; 3] = [
    "METACODES_OPENAI_PROTOCOL",
    "METACODES_RECORD_DIR",
    "METACODES_LONG_HORIZON_ARM",
];

pub struct HandBack {
    pub program: PathBuf,
    pub args: Vec<OsString>,
    pub handed_over_as: Option<OsString>,
}

impl HandBack {
    pub fn beside(install: &Path, args: Vec<OsString>, handed_over_as: Option<OsString>) -> Self {
        Self {
            program: install.join(CLI_PROGRAM),
            args,
            handed_over_as,
        }
    }

    pub fn from_process(args: Vec<OsString>) -> Option<Self> {
        let install = crate::kernel::install_dir()?;
        Some(Self::beside(
            &install,
            args,
            std::env::var_os(INVOKED_COMMAND_ENV),
        ))
    }

    pub fn command(&self) -> Command {
        let mut command = Command::new(&self.program);
        command.args(&self.args).env(CHOICE_ENV, ZIG_CHOICE);
        if self.handed_over_as.is_some() {
            command.env(UPDATE_CHECK_OFF_ENV, "1");
            command.env(TERMINAL_SETUP_OFFER_OFF_ENV, "1");
        }
        #[cfg(unix)]
        if let Some(name) = self.command_name() {
            std::os::unix::process::CommandExt::arg0(&mut command, name);
        }
        command
    }

    pub fn command_name(&self) -> Option<&str> {
        self.handed_over_as
            .as_ref()
            .and_then(|name| name.to_str())
            .filter(|name| is_command_name(name))
    }
}

pub fn note(unsupported: &str) -> String {
    format!("note: metacodes-tui does not take '{unsupported}'; using the built-in interface")
}

pub fn zig_only_env(set: impl Fn(&str) -> bool) -> Option<&'static str> {
    ZIG_ONLY_ENVS.into_iter().find(|name| set(name))
}

pub fn env_note(name: &str) -> String {
    format!("note: metacodes-tui does not read {name}; using the built-in interface")
}

#[cfg(unix)]
pub fn replace_with(mut command: Command) -> std::io::Error {
    std::os::unix::process::CommandExt::exec(&mut command)
}

#[cfg(windows)]
pub fn replace_with(mut command: Command) -> std::io::Error {
    use windows_sys::Win32::Foundation::TRUE;
    use windows_sys::Win32::System::Console::SetConsoleCtrlHandler;
    unsafe { SetConsoleCtrlHandler(Some(leave_interrupts_to_the_child), TRUE) };
    match command.status() {
        Ok(status) => std::process::exit(status.code().unwrap_or(1)),
        Err(err) => err,
    }
}

#[cfg(windows)]
unsafe extern "system" fn leave_interrupts_to_the_child(kind: u32) -> windows_sys::core::BOOL {
    use windows_sys::Win32::Foundation::FALSE;
    use windows_sys::Win32::Foundation::TRUE;
    use windows_sys::Win32::System::Console::CTRL_BREAK_EVENT;
    use windows_sys::Win32::System::Console::CTRL_C_EVENT;
    if kind == CTRL_C_EVENT || kind == CTRL_BREAK_EVENT {
        TRUE
    } else {
        FALSE
    }
}
