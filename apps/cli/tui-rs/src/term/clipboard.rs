use std::io::Write;
use std::num::NonZeroUsize;
use std::path::Path;
use std::process::Child;
use std::process::ChildStdin;
use std::process::Command;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicU8;
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::thread::JoinHandle;
use std::time::Duration;
use std::time::Instant;

pub const PBCOPY: &str = "/usr/bin/pbcopy";
pub const NATIVE_TIMEOUT: Duration = Duration::from_secs(2);
const FEED_STACK: usize = 64 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Piped {
    Copied,
    Failed,
    TimedOut,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CopyNotice {
    SystemClipboard { chars: NonZeroUsize },
    TerminalClipboard { chars: NonZeroUsize },
    TmuxDropped,
    TimedOut { chars: NonZeroUsize },
}

#[derive(Debug)]
pub enum CopyUpdate {
    Output(Vec<u8>),
    Done(Option<CopyNotice>),
}

impl CopyNotice {
    pub fn text(self) -> String {
        self.forms().swap_remove(0)
    }

    pub fn forms(self) -> Vec<String> {
        match self {
            CopyNotice::SystemClipboard { chars } => {
                let count = char_count(chars);
                vec![format!("✓ Copied {count}"), format!("✓ {count}")]
            }
            CopyNotice::TerminalClipboard { chars } => {
                let count = char_count(chars);
                vec![
                    format!("✓ Sent {count} to the terminal's clipboard"),
                    format!("✓ Sent {count}"),
                    format!("✓ {count}"),
                ]
            }
            CopyNotice::TmuxDropped => vec![
                "! tmux did not pass it on: set-clipboard on".to_string(),
                "! tmux: set-clipboard on".to_string(),
                "! set-clipboard on".to_string(),
            ],
            CopyNotice::TimedOut { chars } => {
                let count = char_count(chars);
                vec![
                    format!(
                        "! The system clipboard timed out; sent {count} to the terminal's clipboard"
                    ),
                    format!("! Copy timed out; sent {count}"),
                    "! Copy timed out".to_string(),
                ]
            }
        }
    }

    pub fn warns(self) -> bool {
        matches!(self, CopyNotice::TmuxDropped | CopyNotice::TimedOut { .. })
    }
}

pub fn char_count(chars: NonZeroUsize) -> String {
    let n = chars.get();
    let unit = if n == 1 { "char" } else { "chars" };
    format!("{} {unit}", thousands(n))
}

pub fn thousands(n: usize) -> String {
    let digits = n.to_string();
    let mut out = String::with_capacity(digits.len() + digits.len() / 3);
    for (i, d) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(d);
    }
    out
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TmuxClipboard {
    Unknown,
    PassesOn,
    Drops,
}

static TMUX: AtomicU8 = AtomicU8::new(0);
static NEVER_CANCEL: AtomicBool = AtomicBool::new(false);

pub fn tmux_clipboard(set_clipboard: &str) -> TmuxClipboard {
    match set_clipboard.trim_matches([' ', '\t', '\r', '\n']) {
        "on" => TmuxClipboard::PassesOn,
        "off" | "external" => TmuxClipboard::Drops,
        _ => TmuxClipboard::Unknown,
    }
}

pub fn notice_for(native: Piped, tmux: TmuxClipboard, chars: NonZeroUsize) -> CopyNotice {
    match (native, tmux) {
        (Piped::Copied, _) => CopyNotice::SystemClipboard { chars },
        (_, TmuxClipboard::Drops) => CopyNotice::TmuxDropped,
        (Piped::TimedOut, _) => CopyNotice::TimedOut { chars },
        (Piped::Failed, _) => CopyNotice::TerminalClipboard { chars },
    }
}

pub fn known_tmux() -> TmuxClipboard {
    match TMUX.load(Ordering::Acquire) {
        1 => TmuxClipboard::PassesOn,
        2 => TmuxClipboard::Drops,
        _ => TmuxClipboard::Unknown,
    }
}

fn remember_tmux(value: TmuxClipboard) {
    let code = match value {
        TmuxClipboard::Unknown => 0,
        TmuxClipboard::PassesOn => 1,
        TmuxClipboard::Drops => 2,
    };
    TMUX.store(code, Ordering::Release);
}

pub fn ask_tmux_in_background() {
    std::thread::spawn(|| {
        let Ok(out) = Command::new("/usr/bin/env")
            .args(["tmux", "show-options", "-sv", "set-clipboard"])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
        else {
            return;
        };
        if out.status.success() {
            remember_tmux(tmux_clipboard(&String::from_utf8_lossy(&out.stdout)));
        }
    });
}

pub fn osc52(text: &str) -> String {
    format!("\x1b]52;c;{}\x07", base64(text.as_bytes()))
}

pub fn base64(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b = [
            chunk[0],
            chunk.get(1).copied().unwrap_or(0),
            chunk.get(2).copied().unwrap_or(0),
        ];
        let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        out.push(TABLE[(n >> 18) as usize & 63] as char);
        out.push(TABLE[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 {
            TABLE[(n >> 6) as usize & 63] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[n as usize & 63] as char
        } else {
            '='
        });
    }
    out
}

pub fn pipe_to(program: &Path, text: &str, timeout: Duration) -> Piped {
    pipe_with_args(program, &[], text, Instant::now() + timeout)
}

pub fn pipe_with_args(program: &Path, args: &[&str], text: &str, deadline: Instant) -> Piped {
    pipe_with_args_until(program, args, text, deadline, &NEVER_CANCEL)
}

fn pipe_with_args_until(
    program: &Path,
    args: &[&str],
    text: &str,
    deadline: Instant,
    cancel: &AtomicBool,
) -> Piped {
    let mut command = Command::new(program);
    command
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(&mut command, 0);
    let Ok(mut child) = command.spawn() else {
        return Piped::Failed;
    };
    if let Some(stdin) = child.stdin.take()
        && feed_in_background(stdin, text).is_err()
    {
        stop(&mut child);
        return Piped::Failed;
    }
    loop {
        if cancel.load(Ordering::Acquire) {
            stop(&mut child);
            break Piped::Failed;
        }
        match child.try_wait() {
            Ok(Some(status)) if status.success() => break Piped::Copied,
            Ok(Some(_)) => break Piped::Failed,
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(10)),
            Ok(None) => {
                stop(&mut child);
                break Piped::TimedOut;
            }
            Err(_) => {
                stop(&mut child);
                break Piped::Failed;
            }
        }
    }
}

fn feed_in_background(mut stdin: ChildStdin, text: &str) -> std::io::Result<()> {
    let bytes = text.as_bytes().to_vec();
    std::thread::Builder::new()
        .name("clipboard-feed".to_string())
        .stack_size(FEED_STACK)
        .spawn(move || {
            let _ = stdin.write_all(&bytes);
        })
        .map(drop)
}

fn stop(child: &mut Child) {
    #[cfg(unix)]
    if let Ok(group) = i32::try_from(child.id()) {
        unsafe {
            libc::killpg(group, libc::SIGKILL);
        }
    }
    let _ = child.kill();
    let _ = child.wait();
}

pub fn copy(text: &str, env: &super::env::TerminalEnv, out: &mut impl Write) -> Option<CopyNotice> {
    if env.copies_natively() {
        let native = |text: &str| copy_natively(text, NATIVE_TIMEOUT);
        return copy_with(text, Some(native), known_tmux(), out);
    }
    copy_then_programs(
        text,
        &env.clipboard_programs(),
        known_tmux(),
        NATIVE_TIMEOUT,
        out,
    )
}

pub fn copy_then_programs(
    text: &str,
    programs: &[&[&str]],
    tmux: TmuxClipboard,
    timeout: Duration,
    out: &mut impl Write,
) -> Option<CopyNotice> {
    copy_then_programs_until(text, programs, tmux, timeout, out, &NEVER_CANCEL)
}

fn copy_then_programs_until(
    text: &str,
    programs: &[&[&str]],
    tmux: TmuxClipboard,
    timeout: Duration,
    out: &mut impl Write,
    cancel: &AtomicBool,
) -> Option<CopyNotice> {
    let _ = out.write_all(osc52(text).as_bytes());
    let _ = out.flush();
    let chars = NonZeroUsize::new(text.chars().count())?;
    let mut copied = Piped::Failed;
    for argv in programs {
        if cancel.load(Ordering::Acquire) {
            break;
        }
        let Some((program, args)) = argv.split_first() else {
            continue;
        };
        match pipe_with_args_until(
            Path::new(program),
            args,
            text,
            Instant::now() + timeout,
            cancel,
        ) {
            Piped::Copied => {
                copied = Piped::Copied;
                break;
            }
            Piped::TimedOut => copied = Piped::TimedOut,
            Piped::Failed => {}
        }
    }
    Some(notice_for(copied, tmux, chars))
}

struct UpdateWriter<'a, F>(&'a F);

impl<F: Fn(CopyUpdate)> Write for UpdateWriter<'_, F> {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        (self.0)(CopyUpdate::Output(buf.to_vec()));
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

type CopyTask = Box<dyn FnOnce(&mut dyn Write, &AtomicBool) -> Option<CopyNotice> + Send>;

pub struct CopyWorker {
    tx: Option<mpsc::Sender<CopyTask>>,
    cancel: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl CopyWorker {
    pub fn new(notify: impl Fn(CopyUpdate) + Send + 'static) -> Self {
        let (tx, rx) = mpsc::channel::<CopyTask>();
        let cancel = Arc::new(AtomicBool::new(false));
        let worker_cancel = Arc::clone(&cancel);
        let thread = std::thread::spawn(move || {
            for task in rx {
                if worker_cancel.load(Ordering::Acquire) {
                    break;
                }
                let notice = task(&mut UpdateWriter(&notify), &worker_cancel);
                if !worker_cancel.load(Ordering::Acquire) {
                    notify(CopyUpdate::Done(notice));
                }
            }
        });
        Self {
            tx: Some(tx),
            cancel,
            thread: Some(thread),
        }
    }

    pub fn copy(&self, text: String, env: super::env::TerminalEnv) {
        let tmux = known_tmux();
        self.enqueue(move |mut out, cancel| {
            if env.copies_natively() {
                #[cfg(windows)]
                let native = |text: &str| copy_natively(text, NATIVE_TIMEOUT);
                #[cfg(not(windows))]
                let native = |text: &str| {
                    pipe_with_args_until(
                        Path::new(PBCOPY),
                        &[],
                        text,
                        Instant::now() + NATIVE_TIMEOUT,
                        cancel,
                    )
                };
                copy_with(&text, Some(native), tmux, &mut out)
            } else {
                copy_then_programs_until(
                    &text,
                    &env.clipboard_programs(),
                    tmux,
                    NATIVE_TIMEOUT,
                    &mut out,
                    cancel,
                )
            }
        });
    }

    fn enqueue(
        &self,
        task: impl FnOnce(&mut dyn Write, &AtomicBool) -> Option<CopyNotice> + Send + 'static,
    ) {
        if let Some(tx) = &self.tx {
            let _ = tx.send(Box::new(task));
        }
    }

    pub fn shutdown(&mut self) {
        self.cancel.store(true, Ordering::Release);
        drop(self.tx.take());
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

impl Drop for CopyWorker {
    fn drop(&mut self) {
        self.shutdown();
    }
}

#[cfg(all(test, unix))]
mod background_tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use std::sync::mpsc;

    fn fake(path: &Path, script: &str) {
        std::fs::write(path, script).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[test]
    fn a_hung_helper_does_not_block_the_copy_caller() {
        let dir = tempfile::tempdir().unwrap();
        let stuck = dir.path().join("stuck-copy");
        fake(&stuck, "#!/bin/sh\nexec /bin/sleep 3600\n");
        let (tx, rx) = mpsc::channel();
        let mut worker = CopyWorker::new(move |update| tx.send(update).unwrap());
        let started = Instant::now();
        worker.enqueue(move |mut out, cancel| {
            copy_then_programs_until(
                "hi",
                &[&[stuck.to_str().unwrap()]],
                TmuxClipboard::Unknown,
                Duration::from_millis(200),
                &mut out,
                cancel,
            )
        });
        assert!(started.elapsed() < Duration::from_millis(100));
        let CopyUpdate::Output(bytes) = rx.recv_timeout(Duration::from_secs(5)).unwrap() else {
            panic!("expected OSC 52 output before the copy notice");
        };
        assert_eq!(bytes, osc52("hi").as_bytes());
        let CopyUpdate::Done(notice) = rx.recv_timeout(Duration::from_secs(5)).unwrap() else {
            panic!("expected the copy notice");
        };
        assert_eq!(
            notice,
            Some(CopyNotice::TimedOut {
                chars: NonZeroUsize::new(2).unwrap()
            })
        );
        worker.shutdown();
    }

    #[test]
    fn copy_requests_reach_helpers_and_notices_in_request_order() {
        let dir = tempfile::tempdir().unwrap();
        let log = dir.path().join("calls");
        let first = dir.path().join("first-copy");
        let second = dir.path().join("second-copy");
        fake(
            &first,
            &format!(
                "#!/bin/sh\nprintf 'first\\n' >> '{}'\n/bin/sleep 0.1\n",
                log.display()
            ),
        );
        fake(
            &second,
            &format!("#!/bin/sh\nprintf 'second\\n' >> '{}'\n", log.display()),
        );
        let (tx, rx) = mpsc::channel();
        let mut worker = CopyWorker::new(move |update| tx.send(update).unwrap());
        for (program, text) in [(first, "old"), (second, "latest")] {
            worker.enqueue(move |mut out, cancel| {
                copy_then_programs_until(
                    text,
                    &[&[program.to_str().unwrap()]],
                    TmuxClipboard::Unknown,
                    Duration::from_secs(2),
                    &mut out,
                    cancel,
                )
            });
        }
        for text in ["old", "latest"] {
            let CopyUpdate::Output(bytes) = rx.recv_timeout(Duration::from_secs(5)).unwrap() else {
                panic!("expected OSC 52 output before the copy notice");
            };
            assert_eq!(bytes, osc52(text).as_bytes());
            let CopyUpdate::Done(notice) = rx.recv_timeout(Duration::from_secs(5)).unwrap() else {
                panic!("expected the copy notice");
            };
            assert_eq!(
                notice,
                Some(CopyNotice::SystemClipboard {
                    chars: NonZeroUsize::new(text.chars().count()).unwrap()
                })
            );
        }
        assert_eq!(std::fs::read_to_string(log).unwrap(), "first\nsecond\n");
        worker.shutdown();
    }

    #[test]
    fn shutdown_stops_and_reaps_a_hanging_helper() {
        let dir = tempfile::tempdir().unwrap();
        let stuck = dir.path().join("stuck-copy");
        let pid_path = dir.path().join("pid");
        fake(
            &stuck,
            &format!(
                "#!/bin/sh\nprintf '%s' \"$$\" > '{}'\nexec /bin/sleep 3600\n",
                pid_path.display()
            ),
        );
        let (tx, _rx) = mpsc::channel();
        let mut worker = CopyWorker::new(move |update| tx.send(update).unwrap());
        worker.enqueue(move |mut out, cancel| {
            copy_then_programs_until(
                "hi",
                &[&[stuck.to_str().unwrap()]],
                TmuxClipboard::Unknown,
                Duration::from_secs(30),
                &mut out,
                cancel,
            )
        });
        let deadline = Instant::now() + Duration::from_secs(5);
        let pid = loop {
            if let Ok(pid) = std::fs::read_to_string(&pid_path)
                && let Ok(pid) = pid.parse::<i32>()
            {
                break pid;
            }
            assert!(Instant::now() < deadline, "helper did not start");
            std::thread::sleep(Duration::from_millis(10));
        };
        let started = Instant::now();
        worker.shutdown();
        assert!(started.elapsed() < Duration::from_secs(2));
        assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
    }
}

pub fn copy_with(
    text: &str,
    native: Option<impl FnOnce(&str) -> Piped>,
    tmux: TmuxClipboard,
    out: &mut impl Write,
) -> Option<CopyNotice> {
    let copied = native.map_or(Piped::Failed, |copy| copy(text));
    if copied != Piped::Copied {
        let _ = out.write_all(osc52(text).as_bytes());
        let _ = out.flush();
    }
    NonZeroUsize::new(text.chars().count()).map(|chars| notice_for(copied, tmux, chars))
}

#[cfg(not(windows))]
fn copy_natively(text: &str, timeout: Duration) -> Piped {
    pipe_to(Path::new(PBCOPY), text, timeout)
}

#[cfg(windows)]
fn copy_natively(text: &str, timeout: Duration) -> Piped {
    use windows_sys::Win32::Foundation::GlobalFree;
    use windows_sys::Win32::System::DataExchange::CloseClipboard;
    use windows_sys::Win32::System::DataExchange::EmptyClipboard;
    use windows_sys::Win32::System::DataExchange::OpenClipboard;
    use windows_sys::Win32::System::DataExchange::SetClipboardData;
    use windows_sys::Win32::System::Memory::GMEM_MOVEABLE;
    use windows_sys::Win32::System::Memory::GlobalAlloc;
    use windows_sys::Win32::System::Memory::GlobalLock;
    use windows_sys::Win32::System::Memory::GlobalUnlock;
    use windows_sys::Win32::System::Ole::CF_UNICODETEXT;

    let wide: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
    let deadline = Instant::now() + timeout;
    while unsafe { OpenClipboard(std::ptr::null_mut()) } == 0 {
        if Instant::now() >= deadline {
            return Piped::TimedOut;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    let copied = unsafe {
        let memory = GlobalAlloc(GMEM_MOVEABLE, wide.len() * 2);
        if memory.is_null() {
            false
        } else {
            let target = GlobalLock(memory).cast::<u16>();
            if target.is_null() {
                GlobalFree(memory);
                false
            } else {
                std::ptr::copy_nonoverlapping(wide.as_ptr(), target, wide.len());
                GlobalUnlock(memory);
                let placed = EmptyClipboard() != 0
                    && !SetClipboardData(u32::from(CF_UNICODETEXT), memory).is_null();
                if !placed {
                    GlobalFree(memory);
                }
                placed
            }
        }
    };
    unsafe { CloseClipboard() };
    if copied { Piped::Copied } else { Piped::Failed }
}

pub fn text_from_utf16(units: &[u16]) -> String {
    let end = units.iter().position(|&u| u == 0).unwrap_or(units.len());
    String::from_utf16_lossy(&units[..end])
}

#[cfg(not(windows))]
pub fn read_text() -> Option<String> {
    None
}

#[cfg(windows)]
pub fn read_text() -> Option<String> {
    use windows_sys::Win32::System::DataExchange::CloseClipboard;
    use windows_sys::Win32::System::DataExchange::GetClipboardData;
    use windows_sys::Win32::System::DataExchange::IsClipboardFormatAvailable;
    use windows_sys::Win32::System::DataExchange::OpenClipboard;
    use windows_sys::Win32::System::Memory::GlobalLock;
    use windows_sys::Win32::System::Memory::GlobalSize;
    use windows_sys::Win32::System::Memory::GlobalUnlock;
    use windows_sys::Win32::System::Ole::CF_UNICODETEXT;

    let format = u32::from(CF_UNICODETEXT);
    if unsafe { IsClipboardFormatAvailable(format) } == 0 {
        return None;
    }
    let deadline = Instant::now() + NATIVE_TIMEOUT;
    while unsafe { OpenClipboard(std::ptr::null_mut()) } == 0 {
        if Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    let text = unsafe {
        let memory = GetClipboardData(format);
        if memory.is_null() {
            None
        } else {
            let source = GlobalLock(memory).cast::<u16>();
            if source.is_null() {
                None
            } else {
                let units = std::slice::from_raw_parts(source, GlobalSize(memory) / 2);
                let text = text_from_utf16(units);
                GlobalUnlock(memory);
                Some(text)
            }
        }
    };
    unsafe { CloseClipboard() };
    text
}

#[cfg(all(test, windows))]
mod tests {
    use super::*;

    #[test]
    fn text_put_on_the_windows_clipboard_is_read_back_whole() {
        let before = read_text();
        let text = "第一行\r\nline two 😀";
        if copy_natively(text, NATIVE_TIMEOUT) == Piped::Copied {
            assert_eq!(read_text().as_deref(), Some(text));
        }
        if let Some(before) = before {
            copy_natively(&before, NATIVE_TIMEOUT);
        }
    }
}
