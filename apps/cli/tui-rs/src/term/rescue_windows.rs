use std::cell::UnsafeCell;
use std::sync::Condvar;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicI32;
use std::sync::atomic::AtomicUsize;
use std::sync::atomic::Ordering;
use std::time::Duration;
use std::time::Instant;

use windows_sys::Win32::Foundation::FALSE;
use windows_sys::Win32::Foundation::HANDLE;
use windows_sys::Win32::Foundation::TRUE;
use windows_sys::Win32::Storage::FileSystem::WriteFile;
use windows_sys::Win32::System::Console::CONSOLE_MODE;
use windows_sys::Win32::System::Console::CTRL_BREAK_EVENT;
use windows_sys::Win32::System::Console::CTRL_C_EVENT;
use windows_sys::Win32::System::Console::CTRL_CLOSE_EVENT;
use windows_sys::Win32::System::Console::CTRL_LOGOFF_EVENT;
use windows_sys::Win32::System::Console::CTRL_SHUTDOWN_EVENT;
use windows_sys::Win32::System::Console::ENABLE_ECHO_INPUT;
use windows_sys::Win32::System::Console::ENABLE_LINE_INPUT;
use windows_sys::Win32::System::Console::ENABLE_PROCESSED_INPUT;
use windows_sys::Win32::System::Console::GetConsoleMode;
use windows_sys::Win32::System::Console::GetStdHandle;
use windows_sys::Win32::System::Console::INPUT_RECORD;
use windows_sys::Win32::System::Console::INPUT_RECORD_0;
use windows_sys::Win32::System::Console::KEY_EVENT;
use windows_sys::Win32::System::Console::KEY_EVENT_RECORD;
use windows_sys::Win32::System::Console::KEY_EVENT_RECORD_0;
use windows_sys::Win32::System::Console::LEFT_CTRL_PRESSED;
use windows_sys::Win32::System::Console::STD_INPUT_HANDLE;
use windows_sys::Win32::System::Console::STD_OUTPUT_HANDLE;
use windows_sys::Win32::System::Console::SetConsoleCtrlHandler;
use windows_sys::Win32::System::Console::SetConsoleMode;
use windows_sys::Win32::System::Console::WriteConsoleInputW;
use windows_sys::Win32::System::Diagnostics::Debug::EXCEPTION_POINTERS;
use windows_sys::Win32::System::Diagnostics::Debug::LPTOP_LEVEL_EXCEPTION_FILTER;
use windows_sys::Win32::System::Diagnostics::Debug::SetUnhandledExceptionFilter;
use windows_sys::core::BOOL;

pub use super::undo::sequence;

use super::interrupt::Control;
use super::interrupt::Keys;
use super::interrupt::Taken;

pub const HANGUP: i32 = 1;
pub const CONTROL_C_EXIT: u32 = 0xC000_013A;
pub const CLOSE_GRACE: Duration = Duration::from_millis(4000);
const COOKED_INPUT: CONSOLE_MODE = ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT | ENABLE_PROCESSED_INPUT;

const CAPACITY: usize = 128;
const EXCEPTION_CONTINUE_SEARCH: i32 = 0;

struct Slot<T>(UnsafeCell<T>);

unsafe impl<T> Sync for Slot<T> {}

static ARMED: AtomicBool = AtomicBool::new(false);
static INSTALLED: AtomicBool = AtomicBool::new(false);
static WATCHED: AtomicBool = AtomicBool::new(false);
static LEN: AtomicUsize = AtomicUsize::new(0);
static ENDED_BY: AtomicI32 = AtomicI32::new(0);
static BYTES: Slot<[u8; CAPACITY]> = Slot(UnsafeCell::new([0; CAPACITY]));
static ENDING: (Mutex<bool>, Condvar) = (Mutex::new(false), Condvar::new());
static PREVIOUS: OnceLock<LPTOP_LEVEL_EXCEPTION_FILTER> = OnceLock::new();
static KEYS: Mutex<Keys> = Mutex::new(Keys::Free);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Repair {
    raw_mode: Option<CONSOLE_MODE>,
    retype_ctrl_c: bool,
}

fn repair(input_mode: Option<CONSOLE_MODE>) -> Repair {
    match input_mode {
        Some(mode) => Repair {
            raw_mode: (mode & COOKED_INPUT != 0).then_some(mode & !COOKED_INPUT),
            retype_ctrl_c: mode & ENABLE_PROCESSED_INPUT != 0,
        },
        None => Repair {
            raw_mode: None,
            retype_ctrl_c: false,
        },
    }
}

fn ctrl_c_key() -> INPUT_RECORD {
    INPUT_RECORD {
        EventType: KEY_EVENT as u16,
        Event: INPUT_RECORD_0 {
            KeyEvent: KEY_EVENT_RECORD {
                bKeyDown: TRUE,
                wRepeatCount: 1,
                wVirtualKeyCode: u16::from(b'C'),
                wVirtualScanCode: 0,
                uChar: KEY_EVENT_RECORD_0 {
                    UnicodeChar: u16::from(b'c'),
                },
                dwControlKeyState: LEFT_CTRL_PRESSED,
            },
        },
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CtrlC {
    Default {
        keys: Keys,
    },
    Kept {
        mode: Option<CONSOLE_MODE>,
        raw_set: bool,
        retyped: bool,
    },
    Interrupted,
}

fn control(kind: u32) -> Control {
    match kind {
        CTRL_C_EVENT => Control::CtrlC,
        CTRL_BREAK_EVENT => Control::CtrlBreak,
        _ => Control::Other,
    }
}

fn input_mode(input: HANDLE) -> Option<CONSOLE_MODE> {
    let mut mode = 0;
    (unsafe { GetConsoleMode(input, &mut mode) } != 0).then_some(mode)
}

fn stdin_mode() -> Option<CONSOLE_MODE> {
    input_mode(unsafe { GetStdHandle(STD_INPUT_HANDLE) })
}

fn own_keys(keys: Keys, by: &str) {
    *KEYS.lock().unwrap_or_else(|e| e.into_inner()) = keys;
    super::console_log::record(|| {
        format!(
            "{by} keys={} input_mode={}",
            keys.name(),
            super::console_log::mode(stdin_mode())
        )
    });
}

fn take_ctrl_event(input: HANDLE, kind: u32) -> CtrlC {
    let keys = KEYS.lock().unwrap_or_else(|e| e.into_inner());
    match super::interrupt::take(*keys, control(kind)) {
        Taken::Default => CtrlC::Default { keys: *keys },
        Taken::Interrupt => {
            super::interrupt::raise();
            CtrlC::Interrupted
        }
        Taken::KeepKey => keep_ctrl_c_a_key(input, input_mode(input)),
    }
}

fn keep_ctrl_c_a_key(input: HANDLE, mode: Option<CONSOLE_MODE>) -> CtrlC {
    let needed = repair(mode);
    let raw_set = match needed.raw_mode {
        Some(raw) => unsafe { SetConsoleMode(input, raw) != 0 },
        None => false,
    };
    let retyped = needed.retype_ctrl_c && {
        let key = ctrl_c_key();
        let mut written = 0u32;
        unsafe { WriteConsoleInputW(input, &key, 1, &mut written) != 0 && written == 1 }
    };
    CtrlC::Kept {
        mode,
        raw_set,
        retyped,
    }
}

pub fn keep_mode() {}

pub fn restore_mode() {}

pub fn own_lines() {
    own_keys(Keys::Lines, "own_lines");
    install();
}

pub fn arm_mode_only() {
    own_keys(Keys::Screen, "arm_mode_only");
    ARMED.store(false, Ordering::Release);
    LEN.store(0, Ordering::Release);
    ARMED.store(true, Ordering::Release);
    install();
}

pub fn arm(mouse: bool, kitty: bool, title: bool, focus: bool) {
    own_keys(Keys::Screen, "arm");
    ARMED.store(false, Ordering::Release);
    let bytes = super::undo::rescue_bytes(mouse, kitty, title, focus);
    let len = bytes.len().min(CAPACITY);
    unsafe {
        let slot = &mut *BYTES.0.get();
        slot[..len].copy_from_slice(&bytes.as_bytes()[..len]);
    }
    LEN.store(len, Ordering::Release);
    ARMED.store(true, Ordering::Release);
    install();
}

pub fn disarm() {
    own_keys(Keys::Free, "disarm");
    ARMED.store(false, Ordering::Release);
}

pub fn disarm_keeping_keys() {
    ARMED.store(false, Ordering::Release);
    super::console_log::record(|| {
        format!(
            "disarm_keeping_keys input_mode={}",
            super::console_log::mode(stdin_mode())
        )
    });
}

pub fn ended_by() -> Option<i32> {
    match ENDED_BY.load(Ordering::Acquire) {
        0 => None,
        code => Some(code),
    }
}

pub fn wait_for_ending() {
    WATCHED.store(true, Ordering::Release);
    let (lock, ended) = &ENDING;
    let mut done = lock.lock().unwrap_or_else(|e| e.into_inner());
    while !*done && ended_by().is_none() {
        done = ended.wait(done).unwrap_or_else(|e| e.into_inner());
    }
}

pub fn end_like(sig: i32) {
    super::console_log::record(|| format!("end_like ended_by={sig}"));
    super::console::restore();
    std::process::exit(CONTROL_C_EXIT as i32);
}

pub fn closes(kind: u32) -> bool {
    matches!(
        kind,
        CTRL_CLOSE_EVENT | CTRL_LOGOFF_EVENT | CTRL_SHUTDOWN_EVENT
    )
}

fn wake() {
    let (lock, ended) = &ENDING;
    let mut done = lock.lock().unwrap_or_else(|e| e.into_inner());
    *done = true;
    ended.notify_all();
}

fn rescue() -> bool {
    if !ARMED.swap(false, Ordering::AcqRel) {
        return false;
    }
    let len = LEN.load(Ordering::Acquire);
    unsafe {
        let bytes = &*BYTES.0.get();
        let out = GetStdHandle(STD_OUTPUT_HANDLE);
        let mut done = 0usize;
        while done < len {
            let mut wrote = 0u32;
            let ok = WriteFile(
                out,
                bytes[done..len].as_ptr(),
                (len - done) as u32,
                &mut wrote,
                std::ptr::null_mut(),
            );
            if ok == 0 || wrote == 0 {
                break;
            }
            done += wrote as usize;
        }
    }
    true
}

unsafe extern "system" fn on_control(kind: u32) -> BOOL {
    if control(kind) != Control::Other {
        match take_ctrl_event(unsafe { GetStdHandle(STD_INPUT_HANDLE) }, kind) {
            CtrlC::Kept {
                mode,
                raw_set,
                retyped,
            } => {
                super::console_log::record(|| {
                    format!(
                        "ctrl_event kind={kind} keys=screen input_mode={} raw_set={raw_set} reinjected={retyped} returns=TRUE",
                        super::console_log::mode(mode)
                    )
                });
                return TRUE;
            }
            CtrlC::Interrupted => {
                super::console_log::record(|| {
                    format!(
                        "ctrl_event kind={kind} keys=lines input_mode={} interrupt=raised returns=TRUE",
                        super::console_log::mode(stdin_mode())
                    )
                });
                return TRUE;
            }
            CtrlC::Default { keys } => super::console_log::record(|| {
                format!(
                    "ctrl_event kind={kind} keys={} input_mode={} returns=FALSE",
                    keys.name(),
                    super::console_log::mode(stdin_mode())
                )
            }),
        }
    } else {
        super::console_log::record(|| {
            format!(
                "ctrl_event kind={kind} watched={}",
                WATCHED.load(Ordering::Acquire)
            )
        });
    }
    if closes(kind) && WATCHED.load(Ordering::Acquire) {
        if ENDED_BY
            .compare_exchange(0, HANGUP, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
        {
            wake();
            let deadline = Instant::now() + CLOSE_GRACE;
            while Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(50));
            }
        }
        rescue();
        super::console::restore();
        return TRUE;
    }
    rescue();
    super::console::restore();
    FALSE
}

unsafe extern "system" fn on_crash(info: *const EXCEPTION_POINTERS) -> i32 {
    rescue();
    super::console::restore();
    match PREVIOUS.get().copied().flatten() {
        Some(previous) => unsafe { previous(info) },
        None => EXCEPTION_CONTINUE_SEARCH,
    }
}

pub fn install() {
    if INSTALLED.swap(true, Ordering::AcqRel) {
        return;
    }
    let registered = unsafe { SetConsoleCtrlHandler(Some(on_control), TRUE) } != 0;
    let error = std::io::Error::last_os_error();
    unsafe {
        let previous = SetUnhandledExceptionFilter(Some(on_crash));
        let _ = PREVIOUS.set(previous);
    }
    super::console_log::record(|| {
        format!(
            "handler_registered ok={registered} last_error={} input_mode={}",
            if registered {
                "none".to_owned()
            } else {
                error.to_string()
            },
            super::console_log::mode(stdin_mode())
        )
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    const SHELL_INPUT: CONSOLE_MODE = 0x01f7;

    #[test]
    fn the_exit_wait_ends_before_the_system_ends_a_closed_console() {
        assert!(crate::app::attach::CLOSED_WINDOW_WAIT < CLOSE_GRACE);
    }

    #[test]
    fn a_console_that_took_ctrl_c_as_a_signal_goes_back_to_raw_and_gets_the_key_back() {
        assert_eq!(
            repair(Some(SHELL_INPUT)),
            Repair {
                raw_mode: Some(SHELL_INPUT & !COOKED_INPUT),
                retype_ctrl_c: true,
            }
        );
        assert_eq!(
            repair(Some(ENABLE_PROCESSED_INPUT)),
            Repair {
                raw_mode: Some(0),
                retype_ctrl_c: true,
            }
        );
    }

    #[test]
    fn a_raw_console_is_left_alone_and_nothing_is_typed_twice() {
        let raw = SHELL_INPUT & !COOKED_INPUT;
        assert_eq!(
            repair(Some(raw)),
            Repair {
                raw_mode: None,
                retype_ctrl_c: false,
            }
        );
        assert_eq!(
            repair(Some(raw | ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT)),
            Repair {
                raw_mode: Some(raw),
                retype_ctrl_c: false,
            }
        );
        assert_eq!(
            repair(None),
            Repair {
                raw_mode: None,
                retype_ctrl_c: false,
            }
        );
    }

    #[test]
    fn the_retyped_key_is_a_ctrl_c_press() {
        let record = ctrl_c_key();
        assert_eq!(u32::from(record.EventType), KEY_EVENT);
        let key = unsafe { record.Event.KeyEvent };
        assert_eq!(key.bKeyDown, TRUE);
        assert_eq!(key.wRepeatCount, 1);
        assert_eq!(key.wVirtualKeyCode, u16::from(b'C'));
        assert_eq!(unsafe { key.uChar.UnicodeChar }, u16::from(b'c'));
        assert_eq!(key.dwControlKeyState, LEFT_CTRL_PRESSED);
    }

    static KEYS_IN_TESTS: Mutex<()> = Mutex::new(());

    #[test]
    fn ctrl_c_is_kept_from_ending_the_process_while_the_tui_owns_the_keys_even_after_a_panic_left_the_screen()
     {
        let _alone = KEYS_IN_TESTS.lock().unwrap_or_else(|e| e.into_inner());
        let file = tempfile::tempfile().expect("tempfile");
        let not_a_console = std::os::windows::io::AsRawHandle::as_raw_handle(&file) as HANDLE;
        let kept = CtrlC::Kept {
            mode: None,
            raw_set: false,
            retyped: false,
        };
        own_keys(Keys::Free, "test");
        assert_eq!(
            take_ctrl_event(not_a_console, CTRL_C_EVENT),
            CtrlC::Default { keys: Keys::Free }
        );
        own_keys(Keys::Screen, "test");
        assert_eq!(take_ctrl_event(not_a_console, CTRL_C_EVENT), kept);
        disarm_keeping_keys();
        assert_eq!(take_ctrl_event(not_a_console, CTRL_C_EVENT), kept);
        disarm();
        assert_eq!(
            take_ctrl_event(not_a_console, CTRL_C_EVENT),
            CtrlC::Default { keys: Keys::Free }
        );
    }

    #[test]
    fn the_handler_takes_ctrl_c_and_ctrl_break_in_line_mode_and_leaves_them_to_windows_otherwise() {
        let _alone = KEYS_IN_TESTS.lock().unwrap_or_else(|e| e.into_inner());
        let _pending = super::super::interrupt::PENDING_IN_TESTS
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        super::super::interrupt::take_pending();
        own_keys(Keys::Lines, "test");
        for kind in [CTRL_C_EVENT, CTRL_BREAK_EVENT] {
            assert_eq!(unsafe { on_control(kind) }, TRUE);
            assert!(super::super::interrupt::take_pending());
        }
        own_keys(Keys::Free, "test");
        for kind in [CTRL_C_EVENT, CTRL_BREAK_EVENT] {
            assert_eq!(unsafe { on_control(kind) }, FALSE);
            assert!(!super::super::interrupt::take_pending());
        }
        own_keys(Keys::Screen, "test");
        assert_eq!(unsafe { on_control(CTRL_BREAK_EVENT) }, FALSE);
        assert!(!super::super::interrupt::take_pending());
        own_keys(Keys::Free, "test");
    }

    #[test]
    fn windows_control_events_map_to_the_shared_kinds() {
        assert_eq!(control(CTRL_C_EVENT), Control::CtrlC);
        assert_eq!(control(CTRL_BREAK_EVENT), Control::CtrlBreak);
        assert_eq!(control(CTRL_CLOSE_EVENT), Control::Other);
    }
}
