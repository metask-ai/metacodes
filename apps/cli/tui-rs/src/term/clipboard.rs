use std::io::Write;
use std::num::NonZeroUsize;
use std::path::Path;
use std::process::Child;
use std::process::ChildStdin;
use std::process::Command;
use std::process::Stdio;
use std::sync::atomic::AtomicU8;
use std::sync::atomic::Ordering;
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
        match child.try_wait() {
            Ok(Some(status)) if status.success() => return Piped::Copied,
            Ok(Some(_)) => return Piped::Failed,
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(10)),
            Ok(None) => {
                stop(&mut child);
                return Piped::TimedOut;
            }
            Err(_) => {
                stop(&mut child);
                return Piped::Failed;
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
    let _ = out.write_all(osc52(text).as_bytes());
    let _ = out.flush();
    let chars = NonZeroUsize::new(text.chars().count())?;
    let deadline = Instant::now() + timeout;
    let mut copied = Piped::Failed;
    for argv in programs {
        let Some((program, args)) = argv.split_first() else {
            continue;
        };
        copied = pipe_with_args(Path::new(program), args, text, deadline);
        if copied != Piped::Failed {
            break;
        }
    }
    Some(notice_for(copied, tmux, chars))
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
