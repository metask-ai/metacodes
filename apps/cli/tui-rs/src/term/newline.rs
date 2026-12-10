pub const NEWLINE_ENV: &str = "METACODES_TUI_NEWLINE";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fallback {
    CtrlJ,
    Backslash,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reason {
    SetupAvailable,
    RestartTerminal,
    VscodeRemote,
    Tmux,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Newline {
    ShiftEnter,
    Fallback(Fallback, Option<Reason>),
}

impl Reason {
    pub fn parse(word: &str) -> Option<Self> {
        match word {
            "setup-available" => Some(Self::SetupAvailable),
            "restart-terminal" => Some(Self::RestartTerminal),
            "vscode-remote" => Some(Self::VscodeRemote),
            "tmux" => Some(Self::Tmux),
            _ => None,
        }
    }
}

impl Newline {
    pub const UNKNOWN: Self = Self::Fallback(Fallback::Backslash, None);

    pub fn parse(word: &str) -> Option<Self> {
        let (key, reason) = match word.split_once(':') {
            Some((key, reason)) => (key, Reason::parse(reason)),
            None => (word, None),
        };
        match key {
            "shift-enter" => Some(Self::ShiftEnter),
            "ctrl-j" => Some(Self::Fallback(Fallback::CtrlJ, reason)),
            "backslash" => Some(Self::Fallback(Fallback::Backslash, reason)),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct NewlineHint {
    pub handed: Option<Newline>,
    pub shift_enter_works: bool,
    pub first_message_sent: bool,
}

impl NewlineHint {
    pub fn current(&self) -> Newline {
        if self.shift_enter_works {
            return Newline::ShiftEnter;
        }
        self.handed.unwrap_or(Newline::UNKNOWN)
    }

    pub fn before_first_message(&self) -> Option<(Fallback, Option<Reason>)> {
        if self.first_message_sent || self.shift_enter_works {
            return None;
        }
        match self.handed? {
            Newline::ShiftEnter => None,
            Newline::Fallback(key, reason) => Some((key, reason)),
        }
    }
}

pub fn take_from_process() -> Option<Newline> {
    let handed = std::env::var(NEWLINE_ENV).ok();
    unsafe { std::env::remove_var(NEWLINE_ENV) };
    handed.as_deref().and_then(Newline::parse)
}
