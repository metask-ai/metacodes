use std::io::Write;
use std::num::NonZeroUsize;
use std::path::Path;
use std::process::Command;
use std::process::Stdio;
use std::sync::atomic::AtomicU8;
use std::sync::atomic::Ordering;
use std::time::Duration;
use std::time::Instant;

pub const PBCOPY: &str = "/usr/bin/pbcopy";
const NATIVE_TIMEOUT: Duration = Duration::from_secs(2);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CopyNotice {
    SystemClipboard { chars: NonZeroUsize },
    TerminalClipboard { chars: NonZeroUsize },
    TmuxDropped,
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
        }
    }

    pub fn warns(self) -> bool {
        self == CopyNotice::TmuxDropped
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

pub fn notice_for(copied_natively: bool, tmux: TmuxClipboard, chars: NonZeroUsize) -> CopyNotice {
    if copied_natively {
        return CopyNotice::SystemClipboard { chars };
    }
    if tmux == TmuxClipboard::Drops {
        CopyNotice::TmuxDropped
    } else {
        CopyNotice::TerminalClipboard { chars }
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

pub fn pipe_to(program: &Path, text: &str) -> bool {
    pipe_with_args(program, &[], text)
}

pub fn pipe_with_args(program: &Path, args: &[&str], text: &str) -> bool {
    let Ok(mut child) = Command::new(program)
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    else {
        return false;
    };
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(text.as_bytes());
    }
    let deadline = Instant::now() + NATIVE_TIMEOUT;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return status.success(),
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(10)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return false;
            }
        }
    }
}

pub fn copy(text: &str, env: &super::env::TerminalEnv, out: &mut impl Write) -> Option<CopyNotice> {
    if env.copies_natively() {
        return copy_with(text, Some(copy_natively), known_tmux(), out);
    }
    copy_then_programs(text, &env.clipboard_programs(), known_tmux(), out)
}

pub fn copy_then_programs(
    text: &str,
    programs: &[&[&str]],
    tmux: TmuxClipboard,
    out: &mut impl Write,
) -> Option<CopyNotice> {
    let _ = out.write_all(osc52(text).as_bytes());
    let _ = out.flush();
    let chars = NonZeroUsize::new(text.chars().count())?;
    let copied = programs.iter().any(|argv| match argv.split_first() {
        Some((program, args)) => pipe_with_args(Path::new(program), args, text),
        None => false,
    });
    Some(notice_for(copied, tmux, chars))
}

pub fn copy_with(
    text: &str,
    native: Option<impl FnOnce(&str) -> bool>,
    tmux: TmuxClipboard,
    out: &mut impl Write,
) -> Option<CopyNotice> {
    let copied_natively = native.is_some_and(|copy| copy(text));
    if !copied_natively {
        let _ = out.write_all(osc52(text).as_bytes());
        let _ = out.flush();
    }
    NonZeroUsize::new(text.chars().count()).map(|chars| notice_for(copied_natively, tmux, chars))
}

#[cfg(not(windows))]
fn copy_natively(text: &str) -> bool {
    pipe_to(Path::new(PBCOPY), text)
}

#[cfg(windows)]
fn copy_natively(text: &str) -> bool {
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
    let deadline = Instant::now() + NATIVE_TIMEOUT;
    while unsafe { OpenClipboard(std::ptr::null_mut()) } == 0 {
        if Instant::now() >= deadline {
            return false;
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
    copied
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
        if copy_natively(text) {
            assert_eq!(read_text().as_deref(), Some(text));
        }
        if let Some(before) = before {
            copy_natively(&before);
        }
    }
}
