pub const NO_KEYBOARD_ENHANCEMENT_ENV: &str = "METACODES_NO_KEYBOARD_ENHANCEMENT";
pub const NO_MOUSE_ENV: &str = "METACODES_NO_MOUSE";
pub const SSH_VARIABLES: [&str; 3] = ["SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY"];
pub const WINDOWS_TERMINAL_VARIABLE: &str = "WT_SESSION";

pub const WL_COPY: &[&str] = &["wl-copy"];
pub const XCLIP: &[&str] = &["xclip", "-selection", "clipboard"];
pub const XSEL: &[&str] = &["xsel", "--clipboard", "--input"];

const VSCODE_TERM_PROGRAM: &str = "vscode";
const KITTY_DENY_TERM_PROGRAMS: [&str; 3] = ["Apple_Terminal", VSCODE_TERM_PROGRAM, "Hyper"];
const FOCUS_TERM_PROGRAMS: [&str; 4] = ["iTerm.app", "WezTerm", "ghostty", VSCODE_TERM_PROGRAM];
const KITTY_TERM_PROGRAMS: [&str; 4] = ["iTerm.app", "WezTerm", "ghostty", "WarpTerminal"];

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TerminalEnv {
    pub term: Option<String>,
    pub term_program: Option<String>,
    pub lc_terminal: Option<String>,
    pub tmux: bool,
    pub sty: bool,
    pub zellij: bool,
    pub ssh: bool,
    pub windows_terminal: bool,
    pub no_keyboard_enhancement: bool,
    pub no_mouse: bool,
    pub windows: bool,
    pub wayland_display: bool,
    pub x11_display: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Multiplexer {
    None,
    Tmux,
    GnuScreen,
    Zellij,
    RemoteTmux,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyboardPolicy {
    Enable,
    Disable,
    Probe,
}

impl TerminalEnv {
    pub fn from_process() -> Self {
        Self::from_lookup(|name| std::env::var(name).ok())
    }

    pub fn from_lookup(get: impl Fn(&str) -> Option<String>) -> Self {
        let non_empty = |name: &str| get(name).is_some_and(|v| !v.is_empty());
        Self {
            term: get("TERM"),
            term_program: get("TERM_PROGRAM"),
            lc_terminal: get("LC_TERMINAL"),
            tmux: non_empty("TMUX"),
            sty: non_empty("STY"),
            zellij: get("ZELLIJ").is_some(),
            ssh: SSH_VARIABLES.iter().any(|name| non_empty(name)),
            windows_terminal: non_empty(WINDOWS_TERMINAL_VARIABLE),
            no_keyboard_enhancement: get(NO_KEYBOARD_ENHANCEMENT_ENV).is_some(),
            no_mouse: get(NO_MOUSE_ENV).is_some(),
            windows: cfg!(windows),
            wayland_display: non_empty("WAYLAND_DISPLAY"),
            x11_display: non_empty("DISPLAY"),
        }
    }

    pub fn inner_multiplexer(&self) -> Multiplexer {
        if self.tmux {
            return Multiplexer::Tmux;
        }
        if self.wrapped_by_gnu_screen() {
            return Multiplexer::GnuScreen;
        }
        if self.zellij {
            return Multiplexer::Zellij;
        }
        if self.term.as_deref().is_some_and(|t| t.starts_with("tmux")) {
            return Multiplexer::RemoteTmux;
        }
        Multiplexer::None
    }

    pub fn inside_tmux(&self) -> bool {
        self.inner_multiplexer() == Multiplexer::Tmux
    }

    pub fn inside_gnu_screen(&self) -> bool {
        self.inner_multiplexer() == Multiplexer::GnuScreen
    }

    pub fn wrapped_by_gnu_screen(&self) -> bool {
        if self.sty {
            return true;
        }
        match &self.term {
            Some(term) => !self.tmux && term.starts_with("screen"),
            None => false,
        }
    }

    pub fn resolved_term_program(&self) -> Option<&str> {
        if let Some(program) = self.term_program.as_deref().filter(|p| !p.is_empty()) {
            return Some(program);
        }
        if self.lc_terminal.as_deref() == Some("iTerm2") {
            return Some("iTerm.app");
        }
        None
    }

    pub fn keyboard_policy(&self) -> KeyboardPolicy {
        if self.no_keyboard_enhancement || self.windows {
            return KeyboardPolicy::Disable;
        }
        let mux = match self.inner_multiplexer() {
            Multiplexer::Tmux => MuxClass::Tmux,
            Multiplexer::None => MuxClass::None,
            Multiplexer::GnuScreen | Multiplexer::Zellij | Multiplexer::RemoteTmux => {
                MuxClass::Other
            }
        };
        classify_kitty_keyboard(self.resolved_term_program(), self.term.as_deref(), mux)
    }

    pub fn shift_enter_newline(&self, kitty: bool) -> bool {
        (kitty && !self.inside_tmux()) || self.hosted_by_windows_terminal()
    }

    pub fn ctrl_enter_distinct(&self, kitty: bool) -> bool {
        (kitty && !self.inside_tmux())
            || (self.windows
                && !self.ssh
                && self.term_program.as_deref() != Some(VSCODE_TERM_PROGRAM))
    }

    pub fn hosted_by_windows_terminal(&self) -> bool {
        self.windows
            && self.windows_terminal
            && !self.ssh
            && self.term_program.as_deref() != Some(VSCODE_TERM_PROGRAM)
    }

    pub fn mouse_allowed(&self) -> bool {
        !self.no_mouse && !self.inside_gnu_screen()
    }

    pub fn reports_focus(&self) -> bool {
        if self.windows {
            return false;
        }
        match self.inner_multiplexer() {
            Multiplexer::Tmux => true,
            Multiplexer::GnuScreen | Multiplexer::Zellij | Multiplexer::RemoteTmux => false,
            Multiplexer::None => {
                self.resolved_term_program()
                    .is_some_and(|program| FOCUS_TERM_PROGRAMS.contains(&program))
                    || self.term.as_deref() == Some("xterm-kitty")
            }
        }
    }

    pub fn copies_natively(&self) -> bool {
        (cfg!(target_os = "macos") || cfg!(windows)) && !self.ssh
    }

    pub fn clipboard_programs(&self) -> Vec<&'static [&'static str]> {
        if self.ssh || self.windows {
            return Vec::new();
        }
        let mut programs = Vec::new();
        if self.wayland_display {
            programs.push(WL_COPY);
        }
        if self.x11_display {
            programs.push(XCLIP);
            programs.push(XSEL);
        }
        programs
    }

    pub fn pastes_natively(&self) -> bool {
        self.windows && !self.ssh
    }

    pub fn link_host(&self) -> Option<String> {
        if !self.ssh {
            return None;
        }
        hostname().filter(|h| !h.is_empty() && h.len() <= 255)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MuxClass {
    None,
    Tmux,
    Other,
}

pub fn classify_kitty_keyboard(
    term_program: Option<&str>,
    term: Option<&str>,
    mux: MuxClass,
) -> KeyboardPolicy {
    let Some(term) = term.filter(|t| !t.is_empty() && *t != "dumb") else {
        return KeyboardPolicy::Disable;
    };
    if mux == MuxClass::Tmux {
        return KeyboardPolicy::Enable;
    }
    if kitty_term(term) {
        return KeyboardPolicy::Enable;
    }
    if mux == MuxClass::Other {
        return KeyboardPolicy::Disable;
    }
    if let Some(tp) = term_program {
        if KITTY_DENY_TERM_PROGRAMS.contains(&tp) {
            return KeyboardPolicy::Disable;
        }
        if KITTY_TERM_PROGRAMS.contains(&tp) {
            return KeyboardPolicy::Enable;
        }
    }
    KeyboardPolicy::Probe
}

fn kitty_term(term: &str) -> bool {
    term.contains("kitty") || term == "xterm-ghostty"
}

#[cfg(unix)]
fn hostname() -> Option<String> {
    let mut buf = [0u8; 256];
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) };
    if rc != 0 {
        return None;
    }
    let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    String::from_utf8(buf[..end].to_vec()).ok()
}

#[cfg(windows)]
fn hostname() -> Option<String> {
    use windows_sys::Win32::System::SystemInformation::ComputerNameDnsHostname;
    use windows_sys::Win32::System::SystemInformation::GetComputerNameExW;
    let mut buf = [0u16; 256];
    let mut len = buf.len() as u32;
    let ok = unsafe { GetComputerNameExW(ComputerNameDnsHostname, buf.as_mut_ptr(), &mut len) };
    if ok == 0 {
        return None;
    }
    String::from_utf16(buf.get(..len as usize)?).ok()
}

#[cfg(not(any(unix, windows)))]
fn hostname() -> Option<String> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn system_hostname() -> String {
        let out = std::process::Command::new("hostname")
            .output()
            .expect("run hostname");
        assert!(out.status.success(), "hostname: {}", out.status);
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    }

    #[test]
    fn the_host_name_is_the_one_the_system_reports() {
        assert_eq!(hostname(), Some(system_hostname()));
    }

    #[test]
    fn an_ssh_session_on_windows_names_the_host_like_one_on_posix() {
        for windows in [false, true] {
            let env = TerminalEnv {
                ssh: true,
                windows,
                ..TerminalEnv::default()
            };
            assert_eq!(
                env.link_host(),
                Some(system_hostname()),
                "windows={windows}"
            );
            let local = TerminalEnv {
                ssh: false,
                windows,
                ..TerminalEnv::default()
            };
            assert_eq!(local.link_host(), None, "windows={windows}");
        }
    }

    #[test]
    fn ctrl_enter_distinct_follows_kitty_tmux_and_windows_console() {
        let plain = TerminalEnv::default();
        assert!(plain.ctrl_enter_distinct(true));
        assert!(!plain.ctrl_enter_distinct(false));

        let in_tmux = TerminalEnv {
            tmux: true,
            ..TerminalEnv::default()
        };
        assert!(!in_tmux.ctrl_enter_distinct(true));

        let win = TerminalEnv {
            windows: true,
            ..TerminalEnv::default()
        };
        assert!(win.ctrl_enter_distinct(false));

        let win_ssh = TerminalEnv {
            windows: true,
            ssh: true,
            ..TerminalEnv::default()
        };
        assert!(!win_ssh.ctrl_enter_distinct(false));

        let win_vscode = TerminalEnv {
            windows: true,
            term_program: Some("vscode".into()),
            ..TerminalEnv::default()
        };
        assert!(!win_vscode.ctrl_enter_distinct(false));
    }
}
