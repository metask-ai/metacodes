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
use windows_sys::Win32::Foundation::TRUE;
use windows_sys::Win32::Storage::FileSystem::WriteFile;
use windows_sys::Win32::System::Console::CTRL_CLOSE_EVENT;
use windows_sys::Win32::System::Console::CTRL_LOGOFF_EVENT;
use windows_sys::Win32::System::Console::CTRL_SHUTDOWN_EVENT;
use windows_sys::Win32::System::Console::GetStdHandle;
use windows_sys::Win32::System::Console::STD_OUTPUT_HANDLE;
use windows_sys::Win32::System::Console::SetConsoleCtrlHandler;
use windows_sys::Win32::System::Diagnostics::Debug::EXCEPTION_POINTERS;
use windows_sys::Win32::System::Diagnostics::Debug::LPTOP_LEVEL_EXCEPTION_FILTER;
use windows_sys::Win32::System::Diagnostics::Debug::SetUnhandledExceptionFilter;
use windows_sys::core::BOOL;

pub use super::undo::sequence;

pub const HANGUP: i32 = 1;
pub const CONTROL_C_EXIT: u32 = 0xC000_013A;
pub const CLOSE_GRACE: Duration = Duration::from_millis(4000);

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

pub fn keep_mode() {}

pub fn arm_mode_only() {
    ARMED.store(false, Ordering::Release);
    LEN.store(0, Ordering::Release);
    ARMED.store(true, Ordering::Release);
    install();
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

pub fn end_like(_: i32) {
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
    unsafe {
        SetConsoleCtrlHandler(Some(on_control), TRUE);
        let previous = SetUnhandledExceptionFilter(Some(on_crash));
        let _ = PREVIOUS.set(previous);
    }
}
