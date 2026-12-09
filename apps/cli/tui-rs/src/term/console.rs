use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicU32;
use std::sync::atomic::Ordering;

use windows_sys::Wdk::System::SystemServices::RtlGetVersion;
use windows_sys::Win32::System::Console::ENABLE_PROCESSED_OUTPUT;
use windows_sys::Win32::System::Console::ENABLE_VIRTUAL_TERMINAL_PROCESSING;
use windows_sys::Win32::System::Console::ENABLE_WINDOW_INPUT;
use windows_sys::Win32::System::Console::GetConsoleCP;
use windows_sys::Win32::System::Console::GetConsoleMode;
use windows_sys::Win32::System::Console::GetConsoleOutputCP;
use windows_sys::Win32::System::Console::GetStdHandle;
use windows_sys::Win32::System::Console::STD_HANDLE;
use windows_sys::Win32::System::Console::STD_INPUT_HANDLE;
use windows_sys::Win32::System::Console::STD_OUTPUT_HANDLE;
use windows_sys::Win32::System::Console::SetConsoleCP;
use windows_sys::Win32::System::Console::SetConsoleMode;
use windows_sys::Win32::System::Console::SetConsoleOutputCP;
use windows_sys::Win32::System::SystemInformation::OSVERSIONINFOW;

use super::console_mouse;
use super::console_mouse::InputMode;

pub const UTF8: u32 = 65001;

struct Kept {
    value: AtomicU32,
    saved: AtomicBool,
}

impl Kept {
    const fn new() -> Self {
        Self {
            value: AtomicU32::new(0),
            saved: AtomicBool::new(false),
        }
    }

    fn keep(&self, value: u32) {
        self.value.store(value, Ordering::Release);
        self.saved.store(true, Ordering::Release);
    }

    fn take(&self) -> Option<u32> {
        self.saved
            .swap(false, Ordering::AcqRel)
            .then(|| self.value.load(Ordering::Acquire))
    }
}

static BEGUN: AtomicBool = AtomicBool::new(false);
static VT: AtomicBool = AtomicBool::new(false);
static INPUT_CP: Kept = Kept::new();
static OUTPUT_CP: Kept = Kept::new();
static INPUT_MODE: Kept = Kept::new();
static OUTPUT_MODE: Kept = Kept::new();
static MOUSE_MODE: Kept = Kept::new();

struct StdinMode;

impl InputMode for StdinMode {
    fn mode(&self) -> Option<u32> {
        mode_of(STD_INPUT_HANDLE)
    }

    fn set_mode(&mut self, mode: u32) -> bool {
        set_mode(STD_INPUT_HANDLE, mode)
    }
}

pub fn report_mouse() -> bool {
    match console_mouse::begin(&mut StdinMode) {
        Some(before) => {
            MOUSE_MODE.keep(before);
            true
        }
        None => false,
    }
}

pub fn release_mouse() {
    if let Some(before) = MOUSE_MODE.take() {
        console_mouse::end(&mut StdinMode, before);
    }
}

pub struct Session(());

impl Drop for Session {
    fn drop(&mut self) {
        restore();
    }
}

pub fn begin() -> Session {
    if !BEGUN.swap(true, Ordering::AcqRel) {
        take_over();
        super::rescue::install();
    }
    Session(())
}

pub fn vt() -> bool {
    VT.load(Ordering::Acquire)
}

pub fn build() -> Option<u32> {
    let mut info: OSVERSIONINFOW = unsafe { std::mem::zeroed() };
    info.dwOSVersionInfoSize = std::mem::size_of::<OSVERSIONINFOW>() as u32;
    (unsafe { RtlGetVersion(&mut info) } == 0).then_some(info.dwBuildNumber)
}

fn mode_of(which: STD_HANDLE) -> Option<u32> {
    let mut mode = 0u32;
    let handle = unsafe { GetStdHandle(which) };
    (unsafe { GetConsoleMode(handle, &mut mode) } != 0).then_some(mode)
}

fn set_mode(which: STD_HANDLE, mode: u32) -> bool {
    unsafe { SetConsoleMode(GetStdHandle(which), mode) != 0 }
}

fn take_over() {
    let input_cp = unsafe { GetConsoleCP() };
    if input_cp != 0 {
        INPUT_CP.keep(input_cp);
        unsafe { SetConsoleCP(UTF8) };
    }
    let output_cp = unsafe { GetConsoleOutputCP() };
    if output_cp != 0 {
        OUTPUT_CP.keep(output_cp);
        unsafe { SetConsoleOutputCP(UTF8) };
    }
    if let Some(mode) = mode_of(STD_INPUT_HANDLE) {
        INPUT_MODE.keep(mode);
        set_mode(STD_INPUT_HANDLE, mode | ENABLE_WINDOW_INPUT);
    }
    if let Some(mode) = mode_of(STD_OUTPUT_HANDLE) {
        OUTPUT_MODE.keep(mode);
        let wanted = mode | ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING;
        let on = mode == wanted || set_mode(STD_OUTPUT_HANDLE, wanted);
        VT.store(on, Ordering::Release);
    }
}

pub fn restore() {
    if let Some(mode) = OUTPUT_MODE.take() {
        set_mode(STD_OUTPUT_HANDLE, mode);
    }
    if let Some(mode) = INPUT_MODE.take() {
        MOUSE_MODE.take();
        set_mode(STD_INPUT_HANDLE, mode);
    }
    if let Some(cp) = OUTPUT_CP.take() {
        unsafe { SetConsoleOutputCP(cp) };
    }
    if let Some(cp) = INPUT_CP.take() {
        unsafe { SetConsoleCP(cp) };
    }
}
