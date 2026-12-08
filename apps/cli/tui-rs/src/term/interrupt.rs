use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Keys {
    Free,
    Screen,
    Lines,
}

impl Keys {
    pub fn name(self) -> &'static str {
        match self {
            Keys::Free => "free",
            Keys::Screen => "screen",
            Keys::Lines => "lines",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Control {
    CtrlC,
    CtrlBreak,
    Other,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Taken {
    Default,
    KeepKey,
    Interrupt,
}

impl Taken {
    pub fn handled(self) -> bool {
        self != Taken::Default
    }
}

pub fn take(keys: Keys, control: Control) -> Taken {
    match (keys, control) {
        (Keys::Lines, Control::CtrlC | Control::CtrlBreak) => Taken::Interrupt,
        (Keys::Screen, Control::CtrlC) => Taken::KeepKey,
        _ => Taken::Default,
    }
}

static PENDING: AtomicBool = AtomicBool::new(false);

#[cfg(test)]
pub static PENDING_IN_TESTS: std::sync::Mutex<()> = std::sync::Mutex::new(());

pub fn raise() {
    PENDING.store(true, Ordering::Release);
}

pub fn take_pending() -> bool {
    PENDING.swap(false, Ordering::AcqRel)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn line_mode_takes_ctrl_c_and_ctrl_break_as_an_interrupt() {
        assert_eq!(take(Keys::Lines, Control::CtrlC), Taken::Interrupt);
        assert_eq!(take(Keys::Lines, Control::CtrlBreak), Taken::Interrupt);
        assert!(take(Keys::Lines, Control::CtrlC).handled());
        assert!(take(Keys::Lines, Control::CtrlBreak).handled());
        assert!(!take(Keys::Lines, Control::Other).handled());
    }

    #[test]
    fn the_screen_keeps_ctrl_c_a_key_and_leaves_ctrl_break_to_the_default() {
        assert_eq!(take(Keys::Screen, Control::CtrlC), Taken::KeepKey);
        assert!(take(Keys::Screen, Control::CtrlC).handled());
        assert!(!take(Keys::Screen, Control::CtrlBreak).handled());
        assert!(!take(Keys::Screen, Control::Other).handled());
    }

    #[test]
    fn nobody_owning_the_keys_leaves_every_event_to_the_default_handler() {
        for control in [Control::CtrlC, Control::CtrlBreak, Control::Other] {
            assert_eq!(take(Keys::Free, control), Taken::Default);
            assert!(!take(Keys::Free, control).handled());
        }
    }

    #[test]
    fn a_raised_interrupt_is_taken_once() {
        let _alone = PENDING_IN_TESTS.lock().unwrap_or_else(|e| e.into_inner());
        take_pending();
        assert!(!take_pending());
        raise();
        raise();
        assert!(take_pending());
        assert!(!take_pending());
    }
}
