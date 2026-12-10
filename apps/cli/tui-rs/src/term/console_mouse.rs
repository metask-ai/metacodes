pub const ENABLE_MOUSE_INPUT: u32 = 0x0010;
pub const ENABLE_QUICK_EDIT_MODE: u32 = 0x0040;
pub const ENABLE_EXTENDED_FLAGS: u32 = 0x0080;
pub const OWNED: u32 = ENABLE_MOUSE_INPUT | ENABLE_QUICK_EDIT_MODE | ENABLE_EXTENDED_FLAGS;

pub trait InputMode {
    fn mode(&self) -> Option<u32>;
    fn set_mode(&mut self, mode: u32) -> bool;
}

pub const fn reporting(mode: u32) -> u32 {
    (mode | ENABLE_MOUSE_INPUT | ENABLE_EXTENDED_FLAGS) & !ENABLE_QUICK_EDIT_MODE
}

pub const fn given_back(now: u32, before: u32) -> u32 {
    (now & !OWNED) | (before & OWNED)
}

pub fn begin(console: &mut impl InputMode) -> Option<u32> {
    let before = console.mode()?;
    let wanted = reporting(before);
    (before == wanted || console.set_mode(wanted)).then_some(before)
}

pub fn end(console: &mut impl InputMode, before: u32) {
    if let Some(now) = console.mode() {
        let wanted = given_back(now, before);
        if now != wanted {
            console.set_mode(wanted);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SHELL_INPUT: u32 = 0x01f7;
    const COOKED: u32 = 0x0007;
    const INSERT_AND_AUTO_POSITION: u32 = 0x0120;

    #[derive(Default)]
    struct FakeConsole {
        mode: Option<u32>,
        refuses: bool,
        sets: Vec<u32>,
    }

    impl FakeConsole {
        fn with(mode: u32) -> Self {
            Self {
                mode: Some(mode),
                ..Self::default()
            }
        }
    }

    impl InputMode for FakeConsole {
        fn mode(&self) -> Option<u32> {
            self.mode
        }

        fn set_mode(&mut self, mode: u32) -> bool {
            self.sets.push(mode);
            if self.refuses {
                return false;
            }
            self.mode = Some(mode);
            true
        }
    }

    #[test]
    fn reporting_turns_quick_edit_off_and_mouse_input_on_and_keeps_every_other_bit() {
        let raw = SHELL_INPUT & !COOKED;
        let mut console = FakeConsole::with(raw);
        assert_eq!(begin(&mut console), Some(raw));
        let on = console.mode.unwrap();
        assert_eq!(on & ENABLE_QUICK_EDIT_MODE, 0);
        assert_eq!(
            on & (ENABLE_MOUSE_INPUT | ENABLE_EXTENDED_FLAGS),
            ENABLE_MOUSE_INPUT | ENABLE_EXTENDED_FLAGS
        );
        assert_eq!(on & !OWNED, raw & !OWNED);
        assert_eq!(on & INSERT_AND_AUTO_POSITION, INSERT_AND_AUTO_POSITION);
        assert_eq!(on & COOKED, 0);
    }

    #[test]
    fn a_console_without_mouse_input_or_extended_flags_gets_both() {
        let mut console = FakeConsole::with(0);
        assert_eq!(begin(&mut console), Some(0));
        assert_eq!(
            console.mode,
            Some(ENABLE_MOUSE_INPUT | ENABLE_EXTENDED_FLAGS)
        );
        end(&mut console, 0);
        assert_eq!(console.mode, Some(0));
    }

    #[test]
    fn the_end_puts_back_the_three_mouse_bits_and_leaves_what_changed_meanwhile() {
        let raw = SHELL_INPUT & !COOKED;
        let mut console = FakeConsole::with(raw);
        let before = begin(&mut console).unwrap();
        let cooked_again = console.mode.unwrap() | COOKED;
        console.mode = Some(cooked_again);
        end(&mut console, before);
        assert_eq!(console.mode, Some(SHELL_INPUT));
        assert_eq!(console.sets.len(), 2);
    }

    #[test]
    fn a_console_already_reporting_is_not_written_to_and_stays_as_it_was() {
        let already = reporting(SHELL_INPUT & !COOKED);
        let mut console = FakeConsole::with(already);
        assert_eq!(begin(&mut console), Some(already));
        end(&mut console, already);
        assert_eq!(console.mode, Some(already));
        assert!(console.sets.is_empty());
    }

    #[test]
    fn a_handle_that_is_no_console_or_refuses_the_mode_keeps_nothing_to_put_back() {
        let mut none = FakeConsole::default();
        assert_eq!(begin(&mut none), None);
        end(&mut none, SHELL_INPUT);
        assert!(none.sets.is_empty());
        let mut refusing = FakeConsole {
            refuses: true,
            ..FakeConsole::with(SHELL_INPUT)
        };
        assert_eq!(begin(&mut refusing), None);
        assert_eq!(refusing.mode, Some(SHELL_INPUT));
    }

    #[test]
    fn begin_then_end_is_the_identity_for_every_combination_of_the_three_bits() {
        for bits in 0..8u32 {
            let mut before = INSERT_AND_AUTO_POSITION;
            for (index, flag) in [
                ENABLE_MOUSE_INPUT,
                ENABLE_QUICK_EDIT_MODE,
                ENABLE_EXTENDED_FLAGS,
            ]
            .into_iter()
            .enumerate()
            {
                if bits & (1 << index) != 0 {
                    before |= flag;
                }
            }
            let mut console = FakeConsole::with(before);
            let kept = begin(&mut console).unwrap();
            assert_eq!(console.mode, Some(reporting(before)));
            end(&mut console, kept);
            assert_eq!(console.mode, Some(before), "{before:#06x}");
        }
    }

    #[cfg(windows)]
    #[test]
    fn the_bits_are_the_ones_windows_names() {
        use windows_sys::Win32::System::Console as wincon;
        assert_eq!(ENABLE_MOUSE_INPUT, wincon::ENABLE_MOUSE_INPUT);
        assert_eq!(ENABLE_QUICK_EDIT_MODE, wincon::ENABLE_QUICK_EDIT_MODE);
        assert_eq!(ENABLE_EXTENDED_FLAGS, wincon::ENABLE_EXTENDED_FLAGS);
    }
}
