pub mod backend;
pub mod clipboard;
#[cfg(windows)]
pub mod console;
pub mod console_log;
pub mod console_mouse;
pub mod env;
pub mod input;
pub mod interrupt;
pub mod newline;
pub mod probe;
#[cfg(unix)]
pub mod rescue;
#[cfg(windows)]
#[path = "rescue_windows.rs"]
pub mod rescue;
pub mod title;
pub mod undo;

use std::io;
use std::io::Write;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;

use crossterm::cursor::Show;
use crossterm::event::DisableBracketedPaste;
use crossterm::event::EnableBracketedPaste;
use crossterm::event::KeyboardEnhancementFlags;
use crossterm::event::PopKeyboardEnhancementFlags;
use crossterm::event::PushKeyboardEnhancementFlags;
use crossterm::execute;
use crossterm::terminal::EndSynchronizedUpdate;
use crossterm::terminal::EnterAlternateScreen;
use crossterm::terminal::LeaveAlternateScreen;
use crossterm::terminal::disable_raw_mode;
use crossterm::terminal::enable_raw_mode;

pub const MODIFY_OTHER_KEYS_ON: &str = "\x1b[>4;2m";
pub const MOUSE_ENABLE: &str = "\x1b[?1002h\x1b[?1006h";
pub const MOUSE_DISABLE: &str = "\x1b[?1006l\x1b[?1002l";
pub const MOUSE_LEGACY_DISABLE: &str = "\x1b[?1000l";
pub const MOUSE_OVER_VT: bool = cfg!(not(windows));
pub const FOCUS_ENABLE: &str = "\x1b[?1004h";
pub const FOCUS_DISABLE: &str = "\x1b[?1004l";
pub const AUTOWRAP_OFF: &str = "\x1b[?7l";
pub const AUTOWRAP_ON: &str = "\x1b[?7h";
pub const FAIL_RAW_ENV: &str = "METACODES_TUI_TEST_FAIL_RAW";
pub const NO_VT: &str = "this console does not take VT sequences";

static ACTIVE: AtomicBool = AtomicBool::new(false);
static KITTY: AtomicBool = AtomicBool::new(false);
static MOUSE: AtomicBool = AtomicBool::new(false);
static FOCUS: AtomicBool = AtomicBool::new(false);
static CONTINUED: AtomicBool = AtomicBool::new(false);

#[cfg(unix)]
extern "C" fn on_continue(_: libc::c_int) {
    CONTINUED.store(true, Ordering::SeqCst);
}

#[cfg(unix)]
pub fn install_continue_handler() {
    unsafe {
        let mut action: libc::sigaction = std::mem::zeroed();
        action.sa_sigaction = on_continue as extern "C" fn(libc::c_int) as usize;
        libc::sigemptyset(&mut action.sa_mask);
        action.sa_flags = libc::SA_RESTART;
        libc::sigaction(libc::SIGCONT, &action, std::ptr::null_mut());
    }
}

#[cfg(not(unix))]
pub fn install_continue_handler() {}

#[cfg(any(unix, windows))]
pub fn ended_by() -> Option<i32> {
    rescue::ended_by()
}

#[cfg(not(any(unix, windows)))]
pub fn ended_by() -> Option<i32> {
    None
}

#[cfg(any(unix, windows))]
pub fn spawn_ending_watch(wake: impl FnOnce() + Send + 'static) {
    std::thread::spawn(move || {
        rescue::wait_for_ending();
        wake();
    });
}

#[cfg(not(any(unix, windows)))]
pub fn spawn_ending_watch(_: impl FnOnce() + Send + 'static) {}

#[cfg(any(unix, windows))]
pub fn end_like(sig: i32) {
    rescue::end_like(sig);
}

#[cfg(not(any(unix, windows)))]
pub fn end_like(_: i32) {}

pub fn own_lines() {
    #[cfg(windows)]
    rescue::own_lines();
}

pub fn take_interrupt() -> bool {
    interrupt::take_pending()
}

#[cfg(unix)]
pub fn erase() -> input::Erase {
    input::Erase::from_tty(rescue::erase_char(), controlling_tty_erase)
}

#[cfg(not(unix))]
pub fn erase() -> input::Erase {
    input::Erase::NoTermios
}

#[cfg(unix)]
fn controlling_tty_erase() -> Option<u8> {
    static ERASE: std::sync::OnceLock<Option<u8>> = std::sync::OnceLock::new();
    *ERASE.get_or_init(|| {
        use std::os::fd::AsRawFd;
        let tty = std::fs::File::open("/dev/tty").ok()?;
        let mut mode = std::mem::MaybeUninit::<libc::termios>::uninit();
        if unsafe { libc::tcgetattr(tty.as_raw_fd(), mode.as_mut_ptr()) } != 0 {
            return None;
        }
        Some(unsafe { mode.assume_init_ref() }.c_cc[libc::VERASE])
    })
}

pub fn take_continued() -> bool {
    CONTINUED.swap(false, Ordering::SeqCst)
}

pub struct TermOptions {
    pub keyboard: env::KeyboardPolicy,
    pub probe_background: bool,
    pub mouse: bool,
    pub title: bool,
    pub focus: bool,
}

pub struct TermGuard {
    background: Option<(u8, u8, u8)>,
    kitty: bool,
    mouse: bool,
    title: bool,
    focus: bool,
    startup_text: String,
}

impl TermGuard {
    pub fn enter(options: TermOptions) -> io::Result<Self> {
        #[cfg(windows)]
        if !console::vt() {
            return Err(io::Error::other(NO_VT));
        }
        #[cfg(any(unix, windows))]
        {
            rescue::keep_mode();
            rescue::arm_mode_only();
        }
        if let Err(err) = enable_raw_mode() {
            #[cfg(any(unix, windows))]
            rescue::disarm();
            return Err(err);
        }
        let ask = probe::Ask {
            background: options.probe_background,
            kitty: options.keyboard == env::KeyboardPolicy::Probe,
        };
        let answer = probe::run(ask, probe::BUDGET, probe::LATE_TAIL);
        let kitty = match options.keyboard {
            env::KeyboardPolicy::Enable => true,
            env::KeyboardPolicy::Disable => false,
            env::KeyboardPolicy::Probe => answer.kitty_flags.is_some(),
        };
        let guard = Self {
            background: answer.background,
            kitty,
            mouse: options.mouse,
            title: options.title,
            focus: options.focus,
            startup_text: probe::startup_text(&answer.typed),
        };
        if std::env::var_os(FAIL_RAW_ENV).is_some() {
            let _ = disable_raw_mode();
            #[cfg(any(unix, windows))]
            rescue::disarm();
            return Err(io::Error::other("raw mode refused for the test"));
        }
        guard.engage()?;
        install_panic_hook();
        Ok(guard)
    }

    fn engage(&self) -> io::Result<()> {
        enable_raw_mode()?;
        let mut out = io::stdout();
        ACTIVE.store(true, Ordering::SeqCst);
        execute!(out, EnterAlternateScreen)?;
        let _ = execute!(out, EnableBracketedPaste);
        if self.focus {
            out.write_all(FOCUS_ENABLE.as_bytes())?;
        }
        FOCUS.store(self.focus, Ordering::SeqCst);
        out.write_all(AUTOWRAP_OFF.as_bytes())?;
        if self.kitty {
            execute!(
                out,
                PushKeyboardEnhancementFlags(KeyboardEnhancementFlags::DISAMBIGUATE_ESCAPE_CODES)
            )?;
            out.write_all(MODIFY_OTHER_KEYS_ON.as_bytes())?;
            out.flush()?;
        }
        KITTY.store(self.kitty, Ordering::SeqCst);
        if self.mouse {
            report_mouse(&mut out)?;
        }
        MOUSE.store(self.mouse, Ordering::SeqCst);
        #[cfg(any(unix, windows))]
        rescue::arm(
            self.mouse && MOUSE_OVER_VT,
            self.kitty,
            self.title,
            self.focus,
        );
        Ok(())
    }

    pub fn background(&self) -> Option<(u8, u8, u8)> {
        self.background
    }

    pub fn kitty_enabled(&self) -> bool {
        self.kitty
    }

    pub fn focus_reported(&self) -> bool {
        self.focus
    }

    pub fn mouse_enabled(&self) -> bool {
        self.mouse
    }

    pub fn take_startup_text(&mut self) -> String {
        std::mem::take(&mut self.startup_text)
    }

    pub fn lend(&self) {
        restore();
    }

    pub fn take_back(&self) -> io::Result<()> {
        #[cfg(any(unix, windows))]
        rescue::restore_mode();
        #[cfg(not(windows))]
        {
            let mut out = io::stdout();
            let _ = out.write_all(MOUSE_LEGACY_DISABLE.as_bytes());
            let _ = out.flush();
        }
        self.engage()
    }

    pub fn suspend(&self) -> io::Result<()> {
        self.lend();
        stop_self();
        let back = self.take_back();
        take_continued();
        back
    }

    pub fn reconcile(&self) -> io::Result<bool> {
        #[cfg(unix)]
        let left_by_stop = rescue::take_left_on_stop();
        #[cfg(not(unix))]
        let left_by_stop = false;
        if !left_by_stop {
            restore();
        }
        let _ = disable_raw_mode();
        self.engage()?;
        Ok(left_by_stop)
    }

    pub fn leave(self) -> io::Result<()> {
        restore();
        Ok(())
    }
}

impl Drop for TermGuard {
    fn drop(&mut self) {
        restore();
    }
}

#[cfg(not(windows))]
fn report_mouse(out: &mut impl Write) -> io::Result<()> {
    out.write_all(MOUSE_ENABLE.as_bytes())?;
    out.flush()
}

#[cfg(windows)]
fn report_mouse(_: &mut impl Write) -> io::Result<()> {
    console::report_mouse();
    Ok(())
}

#[cfg(not(windows))]
fn release_mouse(out: &mut impl Write) {
    let _ = out.write_all(MOUSE_DISABLE.as_bytes());
}

#[cfg(windows)]
fn release_mouse(_: &mut impl Write) {
    console::release_mouse();
}

#[cfg(unix)]
pub fn stop_self() {
    unsafe {
        libc::raise(libc::SIGTSTP);
    }
}

#[cfg(not(unix))]
pub fn stop_self() {}

pub fn restore() {
    #[cfg(any(unix, windows))]
    rescue::disarm();
    leave_screen();
}

fn restore_after_panic() {
    #[cfg(windows)]
    rescue::disarm_keeping_keys();
    #[cfg(unix)]
    rescue::disarm();
    leave_screen();
}

fn leave_screen() {
    if !ACTIVE.swap(false, Ordering::SeqCst) {
        return;
    }
    let mut out = io::stdout();
    let _ = execute!(out, EndSynchronizedUpdate);
    if MOUSE.swap(false, Ordering::SeqCst) {
        release_mouse(&mut out);
    }
    #[cfg(not(windows))]
    let _ = out.write_all(MOUSE_LEGACY_DISABLE.as_bytes());
    if KITTY.swap(false, Ordering::SeqCst) {
        let _ = execute!(out, PopKeyboardEnhancementFlags);
        let _ = out.write_all(undo::MODIFY_OTHER_KEYS_OFF.as_bytes());
    }
    if FOCUS.swap(false, Ordering::SeqCst) {
        let _ = out.write_all(FOCUS_DISABLE.as_bytes());
    }
    let _ = out.write_all(AUTOWRAP_ON.as_bytes());
    let _ = execute!(out, DisableBracketedPaste, LeaveAlternateScreen, Show);
    let _ = out.flush();
    let _ = disable_raw_mode();
    #[cfg(any(unix, windows))]
    rescue::restore_mode();
}

fn panic_event(info: &std::panic::PanicHookInfo) -> String {
    match info.location() {
        Some(at) => format!("panic at={}:{}", at.file(), at.line()),
        None => "panic at=unknown".to_owned(),
    }
}

fn handle_panic(
    info: &std::panic::PanicHookInfo,
    restore: impl FnOnce(),
    previous: impl FnOnce(&std::panic::PanicHookInfo),
) {
    console_log::record(|| panic_event(info));
    let caught = CATCHING.with(std::cell::Cell::get);
    if !caught {
        restore();
    }
    if caught || DEFER_PANIC.with(std::cell::Cell::get) {
        let name = std::thread::current()
            .name()
            .unwrap_or("<unnamed>")
            .to_string();
        if let Ok(mut slot) = DEFERRED_PANIC.lock() {
            *slot = Some(format!("\nthread '{name}' {info}"));
            return;
        }
    }
    previous(info);
}

fn install_panic_hook() {
    static INSTALLED: AtomicBool = AtomicBool::new(false);
    if INSTALLED.swap(true, Ordering::SeqCst) {
        return;
    }
    let previous = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        handle_panic(info, restore_after_panic, |info| previous(info));
    }));
}

thread_local! {
    static DEFER_PANIC: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    static CATCHING: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

static CAUGHT_PANIC: AtomicBool = AtomicBool::new(false);

static DEFERRED_PANIC: std::sync::Mutex<Option<String>> = std::sync::Mutex::new(None);

pub fn defer_panic_message(on: bool) {
    DEFER_PANIC.with(|d| d.set(on));
}

pub fn catch_in_job<T>(body: impl FnOnce() -> T) -> std::thread::Result<T> {
    let outer = CATCHING.with(|c| c.replace(true));
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(body));
    CATCHING.with(|c| c.set(outer));
    result
}

pub fn catch_quietly<T>(body: impl FnOnce() -> T) -> std::thread::Result<T> {
    let result = catch_in_job(body);
    if result.is_err() {
        CAUGHT_PANIC.store(true, Ordering::SeqCst);
    }
    result
}

pub fn caught_panic() -> bool {
    CAUGHT_PANIC.load(Ordering::SeqCst)
}

pub fn print_deferred_panic() {
    let message = DEFERRED_PANIC.lock().ok().and_then(|mut slot| slot.take());
    if let Some(message) = message {
        eprintln!("{message}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    static HOOK_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn a_panic_is_logged_by_where_it_happened_and_never_by_what_it_said() {
        let _guard = HOOK_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        static SEEN: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());
        let me = std::thread::current().id();
        let previous = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            if std::thread::current().id() == me {
                SEEN.lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .push(panic_event(info));
            }
        }));
        let formatted = line!() + 1;
        let first = std::panic::catch_unwind(|| panic!("token={}", "sk-secret-123"));
        let expected = line!() + 1;
        let second = std::panic::catch_unwind(|| "x".parse::<u8>().expect("password hunter2"));
        std::panic::set_hook(previous);
        assert!(first.is_err() && second.is_err());
        let seen = std::mem::take(&mut *SEEN.lock().unwrap_or_else(|e| e.into_inner()));
        assert_eq!(
            seen,
            vec![
                format!("panic at={}:{formatted}", file!()),
                format!("panic at={}:{expected}", file!()),
            ]
        );
    }

    #[test]
    fn caught_panic_skips_restore_while_uncaught_panic_restores() {
        let _guard = HOOK_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        static RESTORED: AtomicBool = AtomicBool::new(false);
        static SAW_CATCHING: AtomicBool = AtomicBool::new(false);
        static PREVIOUS_CALLED: AtomicBool = AtomicBool::new(false);
        let me = std::thread::current().id();
        let saved_deferred = DEFERRED_PANIC.lock().ok().and_then(|mut s| s.take());
        let previous = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            if std::thread::current().id() == me {
                SAW_CATCHING.store(CATCHING.with(std::cell::Cell::get), Ordering::SeqCst);
                handle_panic(
                    info,
                    || RESTORED.store(true, Ordering::SeqCst),
                    |_| PREVIOUS_CALLED.store(true, Ordering::SeqCst),
                );
            }
        }));

        RESTORED.store(false, Ordering::SeqCst);
        PREVIOUS_CALLED.store(false, Ordering::SeqCst);
        let caught = catch_in_job(|| panic!("caught callback panic"));
        assert!(caught.is_err());
        assert!(SAW_CATCHING.load(Ordering::SeqCst));
        assert!(!RESTORED.load(Ordering::SeqCst));
        assert!(!PREVIOUS_CALLED.load(Ordering::SeqCst));
        assert!(!CATCHING.with(std::cell::Cell::get));

        let outer = catch_in_job(|| {
            RESTORED.store(false, Ordering::SeqCst);
            let inner = catch_in_job(|| panic!("nested caught panic"));
            assert!(inner.is_err());
            assert!(SAW_CATCHING.load(Ordering::SeqCst));
            assert!(!RESTORED.load(Ordering::SeqCst));
            assert!(CATCHING.with(std::cell::Cell::get));
        });
        assert!(outer.is_ok());
        assert!(!CATCHING.with(std::cell::Cell::get));

        RESTORED.store(false, Ordering::SeqCst);
        PREVIOUS_CALLED.store(false, Ordering::SeqCst);
        let uncaught = std::panic::catch_unwind(|| panic!("uncaught panic"));
        assert!(uncaught.is_err());
        assert!(!SAW_CATCHING.load(Ordering::SeqCst));
        assert!(RESTORED.load(Ordering::SeqCst));
        assert!(PREVIOUS_CALLED.load(Ordering::SeqCst));

        std::panic::set_hook(previous);
        if let Ok(mut slot) = DEFERRED_PANIC.lock() {
            *slot = saved_deferred;
        }
    }
}
