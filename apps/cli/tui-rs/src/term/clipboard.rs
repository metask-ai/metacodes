use std::io::Write;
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
    SystemClipboard,
    TerminalClipboard,
    TmuxDropped,
}

impl CopyNotice {
    pub fn text(self) -> &'static str {
        match self {
            CopyNotice::SystemClipboard => "Copied to clipboard",
            CopyNotice::TerminalClipboard => "Sent to the terminal's clipboard",
            CopyNotice::TmuxDropped => "tmux did not pass it on: set-clipboard on",
        }
    }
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

pub fn notice_for(copied_natively: bool, tmux: TmuxClipboard) -> CopyNotice {
    if copied_natively {
        return CopyNotice::SystemClipboard;
    }
    if tmux == TmuxClipboard::Drops {
        CopyNotice::TmuxDropped
    } else {
        CopyNotice::TerminalClipboard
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
    let Ok(mut child) = Command::new(program)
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

pub fn copy(text: &str, env: &super::env::TerminalEnv, out: &mut impl Write) -> CopyNotice {
    let _ = out.write_all(osc52(text).as_bytes());
    let _ = out.flush();
    let native = env.copies_natively() && pipe_to(Path::new(PBCOPY), text);
    notice_for(native, known_tmux())
}
