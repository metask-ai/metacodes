use std::cell::UnsafeCell;
use std::mem::MaybeUninit;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicI32;
use std::sync::atomic::AtomicU8;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::AtomicUsize;
use std::sync::atomic::Ordering;

pub use super::undo::sequence;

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

pub const ENDING: [libc::c_int; 5] = [
    libc::SIGTERM,
    libc::SIGHUP,
    libc::SIGINT,
    libc::SIGUSR1,
    libc::SIGUSR2,
];
pub const ENDING_LIMIT_S: libc::c_uint =
    crate::app::attach::EXIT_CEILING.as_secs() as libc::c_uint + 10;
const LAST_RESORT_S: libc::c_uint = 1;
const SAME_CLOSING_MS: u64 = 200;

const CAPACITY: usize = 128;

struct Slot<T>(UnsafeCell<T>);

unsafe impl<T> Sync for Slot<T> {}

static ARMED: AtomicBool = AtomicBool::new(false);
static LEFT_ON_STOP: AtomicBool = AtomicBool::new(false);
static INSTALLED: AtomicBool = AtomicBool::new(false);
static SAVED: AtomicBool = AtomicBool::new(false);
static ERASE: AtomicU8 = AtomicU8::new(0);
static LEN: AtomicUsize = AtomicUsize::new(0);
static ENDED_BY: AtomicU64 = AtomicU64::new(0);
static WAKE_READ: AtomicI32 = AtomicI32::new(-1);
static WAKE_WRITE: AtomicI32 = AtomicI32::new(-1);
static BYTES: Slot<[u8; CAPACITY]> = Slot(UnsafeCell::new([0; CAPACITY]));
static MODE: Slot<MaybeUninit<libc::termios>> = Slot(UnsafeCell::new(MaybeUninit::uninit()));
static PREVIOUS: Slot<[MaybeUninit<libc::sigaction>; 8]> =
    Slot(UnsafeCell::new([MaybeUninit::uninit(); 8]));

pub fn keep_mode() {
    if SAVED.load(Ordering::Acquire) || unsafe { libc::isatty(0) } != 1 {
        return;
    }
    let mut mode = MaybeUninit::<libc::termios>::uninit();
    if unsafe { libc::tcgetattr(0, mode.as_mut_ptr()) } != 0 {
        return;
    }
    unsafe {
        ERASE.store(mode.assume_init_ref().c_cc[libc::VERASE], Ordering::Release);
        *MODE.0.get() = mode;
    }
    SAVED.store(true, Ordering::Release);
}

pub fn erase_char() -> Option<u8> {
    SAVED
        .load(Ordering::Acquire)
        .then(|| ERASE.load(Ordering::Acquire))
}

pub fn restore_mode() {
    if !SAVED.load(Ordering::Acquire) {
        return;
    }
    unsafe {
        libc::tcsetattr(0, libc::TCSANOW, (*MODE.0.get()).as_ptr());
    }
}

pub fn arm(mouse: bool, kitty: bool, title: bool, focus: bool) {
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

pub fn arm_mode_only() {
    ARMED.store(false, Ordering::Release);
    LEN.store(0, Ordering::Release);
    ARMED.store(true, Ordering::Release);
    install();
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct FirstSignal {
    signal: libc::c_int,
    at_ms: u64,
}

impl FirstSignal {
    fn pack(self) -> u64 {
        self.at_ms << 8 | self.signal as u64
    }

    fn unpack(packed: u64) -> Option<Self> {
        (packed != 0).then_some(Self {
            signal: (packed & 0xff) as libc::c_int,
            at_ms: packed >> 8,
        })
    }

    fn is_cut_short_by(self, next: Self) -> bool {
        let same_closing =
            self.signal == libc::SIGHUP && next.at_ms.saturating_sub(self.at_ms) < SAME_CLOSING_MS;
        next.signal != libc::SIGHUP && !same_closing
    }
}

fn now_ms() -> u64 {
    unsafe {
        let mut now: libc::timespec = std::mem::zeroed();
        libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut now);
        now.tv_sec as u64 * 1_000 + now.tv_nsec as u64 / 1_000_000
    }
}

pub fn ended_by() -> Option<libc::c_int> {
    FirstSignal::unpack(ENDED_BY.load(Ordering::Acquire)).map(|first| first.signal)
}

pub fn wait_for_ending() {
    let fd = WAKE_READ.load(Ordering::Acquire);
    if fd < 0 {
        return;
    }
    let mut byte = 0u8;
    loop {
        let n = unsafe { libc::read(fd, (&mut byte as *mut u8).cast(), 1) };
        if n > 0 || ended_by().is_some() {
            return;
        }
        if n == 0 || std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
            std::thread::park();
        }
    }
}

pub fn end_like(sig: libc::c_int) {
    unsafe {
        let mut default: libc::sigaction = std::mem::zeroed();
        default.sa_sigaction = libc::SIG_DFL;
        libc::sigemptyset(&mut default.sa_mask);
        libc::sigaction(sig, &default, std::ptr::null_mut());
        let mut unblock: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut unblock);
        libc::sigaddset(&mut unblock, sig);
        libc::pthread_sigmask(libc::SIG_UNBLOCK, &unblock, std::ptr::null_mut());
        libc::raise(sig);
    }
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

extern "C" fn on_deadline(sig: libc::c_int) {
    unsafe {
        libc::alarm(LAST_RESORT_S);
    }
    rescue();
    end_like(sig);
}

fn limit_ending() {
    unsafe {
        let mut action: libc::sigaction = std::mem::zeroed();
        action.sa_sigaction = on_deadline as extern "C" fn(libc::c_int) as usize;
        libc::sigemptyset(&mut action.sa_mask);
        action.sa_flags = libc::SA_RESETHAND | libc::SA_NODEFER;
        libc::sigaction(libc::SIGALRM, &action, std::ptr::null_mut());
        libc::alarm(ENDING_LIMIT_S);
    }
}

fn unblock_deadline() {
    unsafe {
        let mut deadline: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut deadline);
        libc::sigaddset(&mut deadline, libc::SIGALRM);
        libc::pthread_sigmask(libc::SIG_UNBLOCK, &deadline, std::ptr::null_mut());
    }
}

extern "C" fn on_ending(sig: libc::c_int) {
    let received = FirstSignal {
        signal: sig,
        at_ms: now_ms(),
    };
    if let Err(first) =
        ENDED_BY.compare_exchange(0, received.pack(), Ordering::AcqRel, Ordering::Acquire)
    {
        if FirstSignal::unpack(first).is_some_and(|first| first.is_cut_short_by(received)) {
            rescue();
            end_like(sig);
        }
        return;
    }
    limit_ending();
    let fd = WAKE_WRITE.load(Ordering::Acquire);
    if fd >= 0 {
        let byte = 1u8;
        unsafe {
            libc::write(fd, (&byte as *const u8).cast(), 1);
        }
    }
}

pub fn take_left_on_stop() -> bool {
    LEFT_ON_STOP.swap(false, Ordering::AcqRel)
}

extern "C" fn on_stop(_: libc::c_int) {
    let was_armed = rescue();
    if was_armed {
        LEFT_ON_STOP.store(true, Ordering::Release);
    }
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
        if stop.sa_sigaction != libc::SIG_IGN {
            let mut action: libc::sigaction = std::mem::zeroed();
            action.sa_sigaction = on_stop as extern "C" fn(libc::c_int) as usize;
            libc::sigemptyset(&mut action.sa_mask);
            libc::sigaction(libc::SIGTSTP, &action, std::ptr::null_mut());
        }
    }
    install_ending();
}

fn install_ending() {
    unblock_deadline();
    let mut ends = [0 as libc::c_int; 2];
    if unsafe { libc::pipe(ends.as_mut_ptr()) } == 0 {
        for fd in ends {
            unsafe {
                libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
            }
        }
        unsafe {
            libc::fcntl(ends[1], libc::F_SETFL, libc::O_NONBLOCK);
        }
        WAKE_READ.store(ends[0], Ordering::Release);
        WAKE_WRITE.store(ends[1], Ordering::Release);
    }
    for sig in ENDING {
        unsafe {
            let mut previous: libc::sigaction = std::mem::zeroed();
            libc::sigaction(sig, std::ptr::null(), &mut previous);
            if previous.sa_sigaction == libc::SIG_IGN {
                continue;
            }
            let mut action: libc::sigaction = std::mem::zeroed();
            action.sa_sigaction = on_ending as extern "C" fn(libc::c_int) as usize;
            libc::sigemptyset(&mut action.sa_mask);
            action.sa_flags = libc::SA_RESTART;
            libc::sigaction(sig, &action, std::ptr::null_mut());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn end_of(child: impl FnOnce() -> libc::c_int) -> libc::c_int {
        unsafe {
            match libc::fork() {
                -1 => panic!("fork"),
                0 => libc::_exit(child()),
                pid => {
                    let mut status = 0;
                    while libc::waitpid(pid, &mut status, 0) < 0 {}
                    status
                }
            }
        }
    }

    unsafe fn ignore_and_block_the_alarm() {
        unsafe {
            let mut alarm: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut alarm);
            libc::sigaddset(&mut alarm, libc::SIGALRM);
            libc::pthread_sigmask(libc::SIG_BLOCK, &alarm, std::ptr::null_mut());
            libc::signal(libc::SIGALRM, libc::SIG_IGN);
        }
    }

    fn deadline_state() -> (usize, bool) {
        unsafe {
            let mut action: libc::sigaction = std::mem::zeroed();
            libc::sigaction(libc::SIGALRM, std::ptr::null(), &mut action);
            let mut blocked: libc::sigset_t = std::mem::zeroed();
            libc::pthread_sigmask(libc::SIG_BLOCK, std::ptr::null(), &mut blocked);
            (
                action.sa_sigaction,
                libc::sigismember(&blocked, libc::SIGALRM) == 1,
            )
        }
    }

    fn assert_external_signal_uses_graceful_exit(sig: libc::c_int) {
        let status = end_of(|| unsafe {
            libc::signal(sig, libc::SIG_DFL);
            install_ending();
            let mut action: libc::sigaction = std::mem::zeroed();
            libc::sigaction(sig, std::ptr::null(), &mut action);
            if action.sa_sigaction != on_ending as extern "C" fn(libc::c_int) as usize {
                return 1;
            }
            on_ending(sig);
            if ended_by() != Some(sig) {
                return 2;
            }
            wait_for_ending();
            libc::alarm(0);
            0
        });
        assert!(libc::WIFEXITED(status), "signal {sig}: {status}");
        assert_eq!(libc::WEXITSTATUS(status), 0, "signal {sig}");
    }

    #[test]
    fn external_sigint_wakes_the_graceful_exit() {
        assert_external_signal_uses_graceful_exit(libc::SIGINT);
    }

    #[test]
    fn external_sigusr1_wakes_the_graceful_exit() {
        assert_external_signal_uses_graceful_exit(libc::SIGUSR1);
    }

    #[test]
    fn external_sigusr2_wakes_the_graceful_exit() {
        assert_external_signal_uses_graceful_exit(libc::SIGUSR2);
    }

    #[test]
    fn the_first_signal_limits_the_ending_even_if_the_alarm_was_ignored_and_blocked() {
        let status = end_of(|| unsafe {
            ignore_and_block_the_alarm();
            if deadline_state() != (libc::SIG_IGN, true) {
                return 1;
            }
            install_ending();
            if libc::alarm(0) != 0 {
                return 2;
            }
            on_ending(libc::SIGHUP);
            let ours = on_deadline as extern "C" fn(libc::c_int) as usize;
            if deadline_state() != (ours, false) {
                return 3;
            }
            let left = libc::alarm(10);
            if left != ENDING_LIMIT_S && left != ENDING_LIMIT_S - 1 {
                return 4;
            }
            on_ending(libc::SIGHUP);
            let left = libc::alarm(0);
            if left != 10 && left != 9 {
                return 5;
            }
            0
        });
        assert!(libc::WIFEXITED(status), "{status}");
        assert_eq!(libc::WEXITSTATUS(status), 0);
    }

    #[test]
    fn only_a_termination_soon_after_a_hangup_belongs_to_the_same_closing() {
        use libc::SIGHUP;
        use libc::SIGTERM;
        const AT: u64 = 90_000_000;
        for (first, next, after_ms, ends) in [
            (SIGHUP, SIGHUP, 0, false),
            (SIGHUP, SIGHUP, 60_000, false),
            (SIGTERM, SIGHUP, 0, false),
            (SIGTERM, SIGHUP, 60_000, false),
            (SIGHUP, SIGTERM, 0, false),
            (SIGHUP, SIGTERM, 199, false),
            (SIGHUP, SIGTERM, 200, true),
            (SIGHUP, SIGTERM, 60_000, true),
            (SIGTERM, SIGTERM, 0, true),
            (SIGTERM, SIGTERM, 60_000, true),
        ] {
            let signal_at = |signal, at_ms| FirstSignal { signal, at_ms };
            let packed = signal_at(first, AT).pack();
            assert_eq!(FirstSignal::unpack(packed), Some(signal_at(first, AT)));
            assert_eq!(
                signal_at(first, AT).is_cut_short_by(signal_at(next, AT + after_ms)),
                ends,
                "{first} then {next} after {after_ms} ms"
            );
        }
        let earlier = FirstSignal {
            signal: SIGTERM,
            at_ms: AT - 1,
        };
        let hangup = FirstSignal {
            signal: SIGHUP,
            at_ms: AT,
        };
        assert!(!hangup.is_cut_short_by(earlier));
        assert_eq!(FirstSignal::unpack(0), None);
    }

    #[test]
    fn an_ending_that_takes_too_long_is_ended_by_the_alarm() {
        let status = end_of(|| unsafe {
            ignore_and_block_the_alarm();
            install_ending();
            on_ending(libc::SIGHUP);
            libc::alarm(1);
            for _ in 0..100 {
                libc::usleep(100_000);
            }
            0
        });
        assert!(libc::WIFSIGNALED(status), "{status}");
        assert_eq!(libc::WTERMSIG(status), libc::SIGALRM);
    }
}
