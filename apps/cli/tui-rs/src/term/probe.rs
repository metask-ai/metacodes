#[cfg(unix)]
use std::io;
#[cfg(unix)]
use std::io::Write;
use std::time::Duration;
#[cfg(unix)]
use std::time::Instant;

pub const BUDGET: Duration = Duration::from_millis(120);
pub const LATE_TAIL: Duration = Duration::from_millis(200);
pub const SETTLE_MIN: Duration = Duration::from_millis(50);
pub const SETTLE_MAX: Duration = Duration::from_millis(500);
pub const OSC11_QUERY: &str = "\x1b]11;?\x07";
pub const KITTY_QUERY: &str = "\x1b[?u";
pub const DA1_QUERY: &str = "\x1b[c";
pub const QUERY: &str = "\x1b]11;?\x07\x1b[c";

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Ask {
    pub background: bool,
    pub kitty: bool,
}

impl Ask {
    pub fn query(&self) -> Option<String> {
        if !self.background && !self.kitty {
            return None;
        }
        let mut out = String::new();
        if self.background {
            out.push_str(OSC11_QUERY);
        }
        if self.kitty {
            out.push_str(KITTY_QUERY);
        }
        out.push_str(DA1_QUERY);
        Some(out)
    }
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Answer {
    pub background: Option<(u8, u8, u8)>,
    pub kitty_flags: Option<u32>,
    pub done: bool,
    pub typed: Vec<u8>,
    pub round_trip: Option<Duration>,
}

enum Piece {
    Osc(usize),
    KittyFlags(usize, u32),
    Da1(usize),
    Incomplete,
    Other,
}

fn piece(bytes: &[u8]) -> Piece {
    if bytes.len() < 2 {
        return Piece::Incomplete;
    }
    match bytes[1] {
        b']' => {
            let mut j = 2;
            while j < bytes.len() {
                if bytes[j] == 0x07 {
                    return Piece::Osc(j + 1);
                }
                if bytes[j] == 0x1b {
                    if j + 1 >= bytes.len() {
                        return Piece::Incomplete;
                    }
                    if bytes[j + 1] == b'\\' {
                        return Piece::Osc(j + 2);
                    }
                    return Piece::Other;
                }
                j += 1;
            }
            Piece::Incomplete
        }
        b'P' => {
            if bytes.len() < 3 {
                return Piece::Incomplete;
            }
            if !(bytes[2] == b'>' || bytes[2].is_ascii_digit()) {
                return Piece::Other;
            }
            let mut j = 3;
            while j < bytes.len() {
                if bytes[j] == 0x1b {
                    if j + 1 >= bytes.len() {
                        return Piece::Incomplete;
                    }
                    if bytes[j + 1] == b'\\' {
                        return Piece::Osc(j + 2);
                    }
                    return Piece::Other;
                }
                j += 1;
            }
            Piece::Incomplete
        }
        b'[' => {
            if bytes.len() < 3 {
                return Piece::Incomplete;
            }
            if bytes[2] != b'?' {
                return Piece::Other;
            }
            let mut j = 3;
            while j < bytes.len() && (bytes[j].is_ascii_digit() || bytes[j] == b';') {
                j += 1;
            }
            if j >= bytes.len() {
                return Piece::Incomplete;
            }
            let params = &bytes[3..j];
            match bytes[j] {
                b'u' => {
                    let flags = std::str::from_utf8(params)
                        .ok()
                        .and_then(|s| s.parse().ok())
                        .unwrap_or(0);
                    Piece::KittyFlags(j + 1, flags)
                }
                b'c' if !params.is_empty() => Piece::Da1(j + 1),
                _ => Piece::Other,
            }
        }
        _ => Piece::Other,
    }
}

pub fn scan(bytes: &[u8]) -> Answer {
    let mut answer = Answer::default();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] != 0x1b {
            answer.typed.push(bytes[i]);
            i += 1;
            continue;
        }
        match piece(&bytes[i..]) {
            Piece::Osc(len) => {
                if let Some(rgb) = crate::view::theme::parse_osc11(&bytes[i..i + len]) {
                    answer.background = Some(rgb);
                }
                i += len;
            }
            Piece::KittyFlags(len, flags) => {
                answer.kitty_flags = Some(flags);
                i += len;
            }
            Piece::Da1(len) => {
                answer.done = true;
                i += len;
            }
            Piece::Incomplete => break,
            Piece::Other => {
                answer.typed.push(bytes[i]);
                i += 1;
            }
        }
    }
    answer
}

pub fn settle_for(round_trip: Option<Duration>) -> Duration {
    match round_trip {
        Some(rtt) => (rtt * 2).clamp(SETTLE_MIN, SETTLE_MAX),
        None => SETTLE_MIN,
    }
}

pub fn startup_text(typed: &[u8]) -> String {
    let text = String::from_utf8_lossy(typed);
    let mut out = String::new();
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\x1b' => match chars.peek() {
                Some('[') | Some('O') => {
                    chars.next();
                    while let Some(&n) = chars.peek() {
                        chars.next();
                        if ('@'..='~').contains(&n) && n != '[' {
                            break;
                        }
                    }
                }
                Some('\r') | Some('\n') | None => {}
                Some(_) => {
                    chars.next();
                }
            },
            '\r' => {
                if chars.peek() == Some(&'\n') {
                    chars.next();
                }
                out.push('\n');
            }
            '\n' | '\t' => out.push(c),
            '\x7f' | '\x08' => {
                out.pop();
            }
            c if c.is_control() => {}
            c => out.push(c),
        }
    }
    out
}

#[cfg(unix)]
fn wait_readable(left: Duration) -> bool {
    let mut fds = libc::pollfd {
        fd: 0,
        events: libc::POLLIN,
        revents: 0,
    };
    let ms = left.as_millis().clamp(0, i32::MAX as u128) as libc::c_int;
    let rc = unsafe { libc::poll(&mut fds, 1, ms) };
    rc > 0 && fds.revents & libc::POLLIN != 0
}

#[cfg(unix)]
fn read_some(into: &mut Vec<u8>) -> bool {
    let mut buf = [0u8; 1024];
    let n = unsafe { libc::read(0, buf.as_mut_ptr().cast(), buf.len()) };
    if n <= 0 {
        return false;
    }
    into.extend_from_slice(&buf[..n as usize]);
    true
}

#[cfg(unix)]
fn read_until(got: &mut Vec<u8>, deadline: Instant, stop: impl Fn(&[u8]) -> bool) {
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() || !wait_readable(left) || !read_some(got) || stop(got) {
            return;
        }
    }
}

#[cfg(unix)]
pub fn run(ask: Ask, budget: Duration, late_tail: Duration) -> Answer {
    let mut queued = Vec::new();
    while wait_readable(Duration::ZERO) && read_some(&mut queued) {}
    let early = scan(&queued).typed;
    let Some(query) = ask.query() else {
        let mut answer = Answer {
            typed: early,
            ..Answer::default()
        };
        if !queued.is_empty() {
            let mut more = Vec::new();
            read_quiet(&mut more, settle_for(None));
            answer.typed.extend(scan(&more).typed);
        }
        return answer;
    };
    let mut out = io::stdout();
    if out
        .write_all(query.as_bytes())
        .and_then(|()| out.flush())
        .is_err()
    {
        return Answer {
            typed: early,
            ..Answer::default()
        };
    }
    let started = Instant::now();
    let mut got = Vec::new();
    read_until(&mut got, started + budget, |b| scan(b).done);
    let on_time = scan(&got).done;
    let took = started.elapsed();
    let waited = if on_time { took } else { took.max(budget) };
    if !on_time {
        read_until(&mut got, Instant::now() + late_tail, |b| scan(b).done);
    }
    let mut answer = scan(&got);
    if !on_time {
        answer.background = None;
        answer.kitty_flags = None;
    }
    answer.round_trip = on_time.then(|| started.elapsed());
    if !early.is_empty() || !answer.typed.is_empty() {
        read_quiet(&mut got, settle_for(Some(waited)));
    }
    let mut typed = early;
    typed.extend(scan(&got).typed);
    answer.typed = typed;
    answer
}

#[cfg(unix)]
fn read_quiet(into: &mut Vec<u8>, settle: Duration) {
    while wait_readable(settle) && read_some(into) {}
}

#[cfg(not(unix))]
pub fn run(_: Ask, _: Duration, _: Duration) -> Answer {
    Answer::default()
}
