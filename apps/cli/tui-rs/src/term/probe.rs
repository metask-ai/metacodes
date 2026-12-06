use std::io;
use std::io::Write;
use std::time::Duration;
use std::time::Instant;

pub const BUDGET: Duration = Duration::from_millis(120);
pub const QUERY: &str = "\x1b]11;?\x1b\\\x1b[c";

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Answer {
    pub background: Option<(u8, u8, u8)>,
    pub done: bool,
}

pub fn scan(bytes: &[u8]) -> Answer {
    let background = crate::view::theme::parse_osc11(bytes);
    let mut done = false;
    let mut i = 0;
    while i + 2 < bytes.len() {
        if bytes[i] == 0x1b && bytes[i + 1] == b'[' && bytes[i + 2] == b'?' {
            let mut j = i + 3;
            while j < bytes.len() && (bytes[j].is_ascii_digit() || bytes[j] == b';') {
                j += 1;
            }
            if j < bytes.len() && bytes[j] == b'c' && j > i + 3 {
                done = true;
                break;
            }
        }
        i += 1;
    }
    Answer { background, done }
}

#[cfg(unix)]
pub fn background(budget: Duration) -> Option<(u8, u8, u8)> {
    let mut out = io::stdout();
    out.write_all(QUERY.as_bytes()).ok()?;
    out.flush().ok()?;
    let started = Instant::now();
    let mut got = Vec::new();
    loop {
        let left = budget.saturating_sub(started.elapsed());
        if left.is_zero() {
            break;
        }
        let mut fds = libc::pollfd {
            fd: 0,
            events: libc::POLLIN,
            revents: 0,
        };
        let rc = unsafe { libc::poll(&mut fds, 1, left.as_millis().max(1) as libc::c_int) };
        if rc <= 0 {
            break;
        }
        let mut buf = [0u8; 256];
        let n = unsafe { libc::read(0, buf.as_mut_ptr().cast(), buf.len()) };
        if n <= 0 {
            break;
        }
        got.extend_from_slice(&buf[..n as usize]);
        if scan(&got).done {
            break;
        }
    }
    scan(&got).background
}

#[cfg(not(unix))]
pub fn background(_: Duration) -> Option<(u8, u8, u8)> {
    None
}
