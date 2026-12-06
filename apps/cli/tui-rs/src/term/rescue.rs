use std::cell::UnsafeCell;
use std::mem::MaybeUninit;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicUsize;
use std::sync::atomic::Ordering;

pub const FATAL: [libc::c_int; 8] = [
    libc::SIGABRT,
    libc::SIGQUIT,
    libc::SIGALRM,
    libc::SIGSEGV,
    libc::SIGBUS,
    libc::SIGILL,
    libc::SIGFPE,
    libc::SIGTRAP,
];

const CAPACITY: usize = 128;

pub const SYNC_END: &str = "\x1b[?2026l";
pub const PASTE_OFF: &str = "\x1b[?2004l";
pub const KITTY_POP: &str = "\x1b[<u";
pub const LEAVE_ALT: &str = "\x1b[?1049l";
pub const SHOW_CURSOR: &str = "\x1b[?25h";

struct Slot<T>(UnsafeCell<T>);

unsafe impl<T> Sync for Slot<T> {}

static ARMED: AtomicBool = AtomicBool::new(false);
static INSTALLED: AtomicBool = AtomicBool::new(false);
static SAVED: AtomicBool = AtomicBool::new(false);
static LEN: AtomicUsize = AtomicUsize::new(0);
static BYTES: Slot<[u8; CAPACITY]> = Slot(UnsafeCell::new([0; CAPACITY]));
static MODE: Slot<MaybeUninit<libc::termios>> = Slot(UnsafeCell::new(MaybeUninit::uninit()));
static PREVIOUS: Slot<[MaybeUninit<libc::sigaction>; 8]> =
    Slot(UnsafeCell::new([MaybeUninit::uninit(); 8]));

pub fn sequence(mouse: bool, kitty: bool) -> String {
    let mut out = String::from(SYNC_END);
    out.push_str(PASTE_OFF);
    if mouse {
        out.push_str(super::MOUSE_DISABLE);
    }
    if kitty {
        out.push_str(KITTY_POP);
    }
    out.push_str(super::AUTOWRAP_ON);
    out.push_str(LEAVE_ALT);
    out.push_str(SHOW_CURSOR);
    out
}

pub fn keep_mode() {
    if SAVED.load(Ordering::Acquire) || unsafe { libc::isatty(0) } != 1 {
        return;
    }
    let mut mode = MaybeUninit::<libc::termios>::uninit();
    if unsafe { libc::tcgetattr(0, mode.as_mut_ptr()) } != 0 {
        return;
    }
    unsafe {
        *MODE.0.get() = mode;
    }
    SAVED.store(true, Ordering::Release);
}

pub fn arm(mouse: bool, kitty: bool) {
    ARMED.store(false, Ordering::Release);
    let bytes = sequence(mouse, kitty);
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
    ARMED.store(false, Ordering::Release);
}

fn rescue() -> bool {
    if !ARMED.swap(false, Ordering::AcqRel) {
        return false;
    }
    let len = LEN.load(Ordering::Acquire);
    unsafe {
        let bytes = &*BYTES.0.get();
        let mut done = 0;
        while done < len {
            let n = libc::write(1, bytes[done..len].as_ptr().cast(), len - done);
            if n <= 0 {
                break;
            }
            done += n as usize;
        }
        if SAVED.load(Ordering::Acquire) {
            libc::tcsetattr(0, libc::TCSANOW, (*MODE.0.get()).as_ptr());
        }
    }
    true
}

extern "C" fn on_fatal(sig: libc::c_int) {
    rescue();
    if let Some(at) = FATAL.iter().position(|&s| s == sig) {
        unsafe {
            let previous = &(*PREVIOUS.0.get())[at];
            libc::sigaction(sig, previous.as_ptr(), std::ptr::null_mut());
        }
    }
    unsafe {
        libc::raise(sig);
    }
}

extern "C" fn on_stop(_: libc::c_int) {
    let was_armed = rescue();
    unsafe {
        let mut default: libc::sigaction = std::mem::zeroed();
        default.sa_sigaction = libc::SIG_DFL;
        libc::sigemptyset(&mut default.sa_mask);
        let mut ours: libc::sigaction = std::mem::zeroed();
        libc::sigaction(libc::SIGTSTP, &default, &mut ours);
        let mut stopping: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut stopping);
        libc::sigaddset(&mut stopping, libc::SIGTSTP);
        libc::pthread_sigmask(libc::SIG_UNBLOCK, &stopping, std::ptr::null_mut());
        libc::raise(libc::SIGTSTP);
        libc::sigaction(libc::SIGTSTP, &ours, std::ptr::null_mut());
    }
    if was_armed {
        ARMED.store(true, Ordering::Release);
    }
}

fn install() {
    if INSTALLED.swap(true, Ordering::AcqRel) {
        return;
    }
    unsafe {
        let previous = &mut *PREVIOUS.0.get();
        for (at, &sig) in FATAL.iter().enumerate() {
            libc::sigaction(sig, std::ptr::null(), previous[at].as_mut_ptr());
            if previous[at].assume_init_ref().sa_sigaction == libc::SIG_IGN {
                continue;
            }
            let mut action: libc::sigaction = std::mem::zeroed();
            action.sa_sigaction = on_fatal as extern "C" fn(libc::c_int) as usize;
            libc::sigemptyset(&mut action.sa_mask);
            action.sa_flags = libc::SA_ONSTACK;
            libc::sigaction(sig, &action, std::ptr::null_mut());
        }
        let mut stop: libc::sigaction = std::mem::zeroed();
        libc::sigaction(libc::SIGTSTP, std::ptr::null(), &mut stop);
        if stop.sa_sigaction == libc::SIG_IGN {
            return;
        }
        let mut action: libc::sigaction = std::mem::zeroed();
        action.sa_sigaction = on_stop as extern "C" fn(libc::c_int) as usize;
        libc::sigemptyset(&mut action.sa_mask);
        libc::sigaction(libc::SIGTSTP, &action, std::ptr::null_mut());
    }
}
