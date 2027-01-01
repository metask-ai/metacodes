#![allow(dead_code)]

pub mod runnable;

use std::io::Read;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;
use std::time::Instant;

use portable_pty::Child;
use portable_pty::CommandBuilder;
use portable_pty::MasterPty;
use portable_pty::PtySize;
use portable_pty::native_pty_system;

pub const F12: &[u8] = b"\x1b[24~";
pub const PLAY_SPLASH: &str = "TUI_RS_TEST_PLAY_SPLASH";
pub const F9: &[u8] = b"\x1b[20~";
pub const PGUP: &[u8] = b"\x1b[5~";
pub const PGDN: &[u8] = b"\x1b[6~";
pub const CTRL_END: &[u8] = b"\x1b[1;5F";
pub const CTRL_L: &[u8] = b"\x0c";
pub const CTRL_C: &[u8] = b"\x03";
pub const LEFT: &[u8] = b"\x1b[D";
pub const ENTER: &[u8] = b"\r";
pub const MARKS_ENV: &str = "METACODES_TUI_TEST_MARKS";
pub const PLACEHOLDER: &str = "Try \"fix typecheck errors\"";
pub const INJECTED: &str = "\x1b]52;c;aGk=\x07\x1b]0;INJECTED-TITLE\x07\x1b[38;2;1;2;3mtinted\x1b[0m\x1bPINJECTED-DCS\x1b\\\u{9d}52;c;aGk=\x07\u{9b}2J";
pub const INJECTED_SEQUENCES: [&[u8]; 6] = [
    b"\x1b]52",
    b"\x1b]0;INJECTED",
    b"\x1b[38;2;1;2;3m",
    b"\x1bPINJECTED",
    "\u{9d}".as_bytes(),
    "\u{9b}".as_bytes(),
];
#[cfg(windows)]
mod paused {
    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::Foundation::HANDLE;
    use windows_sys::Win32::System::Threading::OpenProcess;
    use windows_sys::Win32::System::Threading::PROCESS_SUSPEND_RESUME;

    #[link(name = "ntdll", kind = "raw-dylib")]
    unsafe extern "system" {
        fn NtSuspendProcess(process: HANDLE) -> i32;
        fn NtResumeProcess(process: HANDLE) -> i32;
    }

    pub fn set(pid: u32, paused: bool) {
        unsafe {
            let process = OpenProcess(PROCESS_SUSPEND_RESUME, 0, pid);
            assert!(!process.is_null(), "{}", std::io::Error::last_os_error());
            let status = if paused {
                NtSuspendProcess(process)
            } else {
                NtResumeProcess(process)
            };
            CloseHandle(process);
            assert_eq!(status, 0);
        }
    }
}

pub const STEP_TIMEOUT: Duration = Duration::from_secs(6);
pub const SESSION_LIMIT: Duration = Duration::from_secs(20);

pub struct Answers {
    pub kitty: bool,
    pub da1: bool,
}

impl Default for Answers {
    fn default() -> Self {
        Self {
            kitty: true,
            da1: true,
        }
    }
}

pub struct Session {
    master: Option<Box<dyn MasterPty + Send>>,
    writer: Box<dyn Write + Send>,
    child: Box<dyn Child + Send + Sync>,
    rx: mpsc::Receiver<Vec<u8>>,
    pub parser: vt100::Parser,
    pub raw: Vec<u8>,
    pub rows: u16,
    pub cols: u16,
    pub started: Instant,
    pub first_frame_at: Option<Duration>,
    answers: Answers,
    scan_from: usize,
    pub dir: tempfile::TempDir,
    pub limit: Duration,
    pub exited: Option<u32>,
}

pub struct Spawn<'a> {
    pub program: &'a str,
    pub args: Vec<String>,
    pub cols: u16,
    pub rows: u16,
    pub answers: Answers,
    pub env: Vec<(String, String)>,
}

impl<'a> Spawn<'a> {
    pub fn demo(script: &str, cols: u16, rows: u16) -> (Self, tempfile::TempDir) {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("demo.script");
        std::fs::write(&path, script).expect("write script");
        (
            Self {
                program: bin(),
                args: vec![
                    "--fake-script".to_string(),
                    path.to_string_lossy().into_owned(),
                ],
                cols,
                rows,
                answers: Answers::default(),
                env: vec![(MARKS_ENV.to_string(), "1".to_string())],
            },
            dir,
        )
    }
}

impl Session {
    pub fn start(spec: Spawn<'_>, dir: tempfile::TempDir) -> Self {
        let cwd = dir.path().to_path_buf();
        Self::start_in(spec, dir, &cwd)
    }

    pub fn start_in(spec: Spawn<'_>, dir: tempfile::TempDir, cwd: &Path) -> Self {
        let pty = native_pty_system()
            .openpty(PtySize {
                rows: spec.rows,
                cols: spec.cols,
                pixel_width: 0,
                pixel_height: 0,
            })
            .expect("openpty");
        let mut cmd = CommandBuilder::new(spec.program);
        cmd.args(&spec.args);
        cmd.env_clear();
        cmd.env("PATH", std::env::var("PATH").unwrap_or_default());
        cmd.env("HOME", dir.path());
        cmd.env("TERM", "xterm-256color");
        cmd.env("LANG", "en_US.UTF-8");
        cmd.env("LC_ALL", "en_US.UTF-8");
        cmd.env("RUST_BACKTRACE", "0");
        cmd.env("BROWSER", "true");
        #[cfg(windows)]
        for name in ["SystemRoot", "windir", "TEMP", "TMP", "ComSpec", "PATHEXT"] {
            if let Some(value) = std::env::var_os(name) {
                cmd.env(name, value);
            }
        }
        if !spec.env.iter().any(|(k, _)| k == PLAY_SPLASH) {
            cmd.env("METACODES_NO_STARTUP_ANIMATION", "1");
        }
        for (k, v) in &spec.env {
            cmd.env(k, v);
        }
        cmd.cwd(cwd);
        let started = Instant::now();
        let child = pty.slave.spawn_command(cmd).expect("spawn");
        drop(pty.slave);
        let mut reader = pty.master.try_clone_reader().expect("reader");
        let writer = pty.master.take_writer().expect("writer");
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let mut buf = [0u8; 16384];
            loop {
                match reader.read(&mut buf) {
                    Ok(0) | Err(_) => return,
                    Ok(n) => {
                        if tx.send(buf[..n].to_vec()).is_err() {
                            return;
                        }
                    }
                }
            }
        });
        Self {
            master: Some(pty.master),
            writer,
            child,
            rx,
            parser: vt100::Parser::new(spec.rows, spec.cols, 0),
            raw: Vec::new(),
            rows: spec.rows,
            cols: spec.cols,
            started,
            first_frame_at: None,
            answers: spec.answers,
            scan_from: 0,
            dir,
            limit: SESSION_LIMIT,
            exited: None,
        }
    }

    pub fn pump(&mut self) {
        assert!(
            self.started.elapsed() < self.limit,
            "session ran longer than {:?}",
            self.limit
        );
        while let Ok(chunk) = self.rx.try_recv() {
            self.parser.process(&chunk);
            self.raw.extend_from_slice(&chunk);
            if self.first_frame_at.is_none() && find(&self.raw, b"\x1b[?2026l").is_some() {
                self.first_frame_at = Some(self.started.elapsed());
            }
        }
        self.answer_queries();
    }

    fn answer_queries(&mut self) {
        let start = self.scan_from;
        let window = &self.raw[start..];
        let mut replies = Vec::new();
        let mut consumed = 0;
        let mut i = 0;
        while i < window.len() {
            let rest = &window[i..];
            if rest.starts_with(b"\x1b[?u") {
                if self.answers.kitty {
                    replies.extend_from_slice(b"\x1b[?0u");
                }
                i += 4;
                consumed = i;
            } else if cfg!(windows) && rest.starts_with(b"\x1b[6n") {
                replies.extend_from_slice(b"\x1b[1;1R");
                i += 4;
                consumed = i;
            } else if rest.starts_with(b"\x1b[c") {
                if self.answers.da1 {
                    replies.extend_from_slice(b"\x1b[?62;22c");
                }
                i += 3;
                consumed = i;
            } else if rest.len() < 4 && rest[0] == 0x1b {
                break;
            } else {
                i += 1;
                consumed = i;
            }
        }
        self.scan_from = start + consumed;
        if !replies.is_empty() {
            self.send(&replies);
        }
    }

    pub fn send(&mut self, bytes: &[u8]) {
        self.writer.write_all(bytes).expect("write to pty");
        self.writer.flush().expect("flush pty");
    }

    pub fn try_send(&mut self, bytes: &[u8]) {
        let _ = self.writer.write_all(bytes);
        let _ = self.writer.flush();
    }

    pub fn send_slowly(&mut self, keys: &[&[u8]]) {
        for key in keys {
            self.send(key);
            self.settle(Duration::from_millis(30));
        }
    }

    pub fn settle(&mut self, d: Duration) {
        let until = Instant::now() + d;
        while Instant::now() < until {
            self.pump();
            thread::sleep(Duration::from_millis(5));
        }
        self.pump();
    }

    pub fn screen(&self) -> &vt100::Screen {
        self.parser.screen()
    }

    pub fn lines(&self) -> Vec<String> {
        self.screen()
            .rows(0, self.cols)
            .map(|r| r.trim_end().to_string())
            .collect()
    }

    pub fn dump(&self) -> String {
        self.lines()
            .iter()
            .enumerate()
            .map(|(i, l)| format!("{i:02}|{l}"))
            .collect::<Vec<_>>()
            .join("\n")
    }

    pub fn wait_for<F: Fn(&Session) -> bool>(&mut self, what: &str, f: F) {
        let deadline = Instant::now() + STEP_TIMEOUT;
        loop {
            self.pump();
            if f(self) {
                return;
            }
            if Instant::now() > deadline {
                panic!("timed out waiting for {what}\n{}", self.dump());
            }
            thread::sleep(Duration::from_millis(5));
        }
    }

    pub fn wait_to_show<T: PartialEq + std::fmt::Debug>(
        &mut self,
        what: &str,
        expected: T,
        shown: impl Fn(&Session) -> T,
    ) {
        self.try_wait_for(STEP_TIMEOUT, |s| shown(s) == expected);
        assert_eq!(shown(self), expected, "{what}\n{}", self.dump());
    }

    pub fn try_wait_for<F: Fn(&Session) -> bool>(&mut self, timeout: Duration, f: F) -> bool {
        let deadline = Instant::now() + timeout;
        loop {
            self.pump();
            if f(self) {
                return true;
            }
            if Instant::now() > deadline {
                return false;
            }
            thread::sleep(Duration::from_millis(5));
        }
    }

    pub fn status(&self) -> String {
        self.mark()
    }

    pub fn footer(&self) -> String {
        self.lines()
            .into_iter()
            .rfind(|l| !l.is_empty())
            .unwrap_or_default()
    }

    pub fn mark(&self) -> String {
        let needle = b"\x1b]7717;";
        let Some(pos) = self.raw.windows(needle.len()).rposition(|w| w == needle) else {
            return String::new();
        };
        let rest = &self.raw[pos + needle.len()..];
        let end = rest.iter().position(|&b| b == 0x07).unwrap_or(rest.len());
        format!("{};", String::from_utf8_lossy(&rest[..end]))
    }

    pub fn keys_since(&self, from: usize) -> Vec<String> {
        let needle = b"\x1b]7718;";
        let mut keys = Vec::new();
        let mut rest = &self.raw[from.min(self.raw.len())..];
        while let Some(pos) = find(rest, needle) {
            rest = &rest[pos + needle.len()..];
            let Some(end) = rest.iter().position(|&b| b == 0x07) else {
                break;
            };
            keys.push(String::from_utf8_lossy(&rest[..end]).into_owned());
            rest = &rest[end + 1..];
        }
        keys
    }

    pub fn body_rows(&self) -> usize {
        self.mark()
            .split(';')
            .find_map(|f| f.strip_prefix("body=").and_then(|v| v.parse().ok()))
            .unwrap_or(0)
    }

    pub fn transcript_rows(&self) -> Vec<String> {
        let lines = self.lines();
        lines[..self.body_rows().min(lines.len())].to_vec()
    }

    pub fn wait_step(&mut self, step: usize) {
        let needle = format!("steps={step};");
        self.wait_for(&format!("status `{needle}`"), |s| {
            s.status().contains(&needle)
        });
        self.settle(Duration::from_millis(40));
    }

    pub fn advance(&mut self, n: usize, expect_step: usize) {
        let mut bytes = Vec::new();
        for _ in 0..n {
            bytes.extend_from_slice(F12);
        }
        self.send(&bytes);
        self.wait_step(expect_step);
    }

    pub fn resize(&mut self, cols: u16, rows: u16) {
        self.settle(Duration::from_millis(30));
        self.parser.screen_mut().set_size(rows, cols);
        self.cols = cols;
        self.rows = rows;
        self.master()
            .resize(PtySize {
                rows,
                cols,
                pixel_width: 0,
                pixel_height: 0,
            })
            .expect("resize");
        let needle = format!("size={cols}x{rows};");
        self.wait_for(&format!("status `{needle}`"), |s| {
            s.status().contains(&needle)
        });
        self.settle(Duration::from_millis(40));
    }

    pub fn count(&self, needle: &[u8]) -> usize {
        count(&self.raw, needle)
    }

    pub fn master(&self) -> &dyn MasterPty {
        self.master.as_deref().expect("the window is open")
    }

    #[cfg(windows)]
    pub fn close_window(&mut self) {
        let master = self.master.take().expect("the window is open");
        thread::spawn(move || drop(master));
    }

    #[cfg(unix)]
    pub fn pause(&self) {
        self.signal(libc::SIGSTOP);
    }

    #[cfg(unix)]
    pub fn unpause(&self) {
        self.signal(libc::SIGCONT);
    }

    #[cfg(unix)]
    pub fn signal(&self, signal: libc::c_int) {
        let pid = self.pid().expect("pid") as libc::pid_t;
        assert_eq!(unsafe { libc::kill(pid, signal) }, 0);
    }

    #[cfg(windows)]
    pub fn pause(&self) {
        paused::set(self.pid().expect("pid"), true);
    }

    #[cfg(windows)]
    pub fn unpause(&self) {
        paused::set(self.pid().expect("pid"), false);
    }

    pub fn kill_hard(&mut self) {
        #[cfg(unix)]
        if let Some(pid) = self.child.process_id() {
            unsafe {
                libc::kill(pid as libc::pid_t, libc::SIGKILL);
            }
        }
        #[cfg(not(unix))]
        let _ = self.child.kill();
        let _ = self.child.wait();
        self.exited = Some(1);
    }

    pub fn is_running(&mut self) -> bool {
        self.pump();
        matches!(self.child.try_wait(), Ok(None))
    }

    pub fn wait_exit(&mut self) -> u32 {
        self.wait_end().0
    }

    pub fn wait_end(&mut self) -> (u32, Option<String>) {
        let deadline = Instant::now() + STEP_TIMEOUT;
        loop {
            self.pump();
            if let Ok(Some(status)) = self.child.try_wait() {
                self.settle(Duration::from_millis(80));
                self.exited = Some(status.exit_code());
                return (status.exit_code(), status.signal().map(str::to_string));
            }
            if Instant::now() > deadline {
                panic!("child did not exit\n{}", self.dump());
            }
            thread::sleep(Duration::from_millis(10));
        }
    }

    pub fn pid(&self) -> Option<u32> {
        self.child.process_id()
    }

    #[cfg(unix)]
    pub fn termios_lflag(&self) -> Option<libc::tcflag_t> {
        let fd = self.master().as_raw_fd()?;
        let mut t: libc::termios = unsafe { std::mem::zeroed() };
        if unsafe { libc::tcgetattr(fd, &mut t) } == 0 {
            Some(t.c_lflag)
        } else {
            None
        }
    }

    pub fn input_rows(&self) -> (usize, usize) {
        let lines = self.lines();
        let bottom = lines.iter().rposition(|l| l.starts_with("──")).unwrap_or(0);
        let mut top = bottom.saturating_sub(1);
        while top > 0 && !lines[top].starts_with("──") {
            top -= 1;
        }
        (top + 1, bottom)
    }

    pub fn draft_lines(&self) -> Vec<String> {
        let lines = self.lines();
        let (a, b) = self.input_rows();
        if a > b {
            return Vec::new();
        }
        lines[a..b]
            .iter()
            .map(|l| l.chars().skip(2).collect::<String>())
            .map(|l| if l == PLACEHOLDER { String::new() } else { l })
            .collect()
    }

    pub fn evidence_dir() -> Option<PathBuf> {
        std::env::var_os("TUI_RS_EVIDENCE_DIR").map(PathBuf::from)
    }

    pub fn save_raw(&self, name: &str) {
        if let Some(dir) = Self::evidence_dir() {
            let _ = std::fs::create_dir_all(&dir);
            let _ = std::fs::write(dir.join(name), &self.raw);
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        if self.exited.is_none() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

const STALL_TICK: Duration = Duration::from_millis(2);
const STALL_KEPT: Duration = Duration::from_millis(20);

pub struct Stalls {
    gaps: Arc<Mutex<Vec<(Instant, Duration)>>>,
    stop: Arc<AtomicBool>,
    ticker: Option<thread::JoinHandle<()>>,
}

impl Stalls {
    pub fn watch() -> Self {
        let gaps = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let ticker = {
            let gaps = Arc::clone(&gaps);
            let stop = Arc::clone(&stop);
            thread::spawn(move || {
                let mut last = Instant::now();
                while !stop.load(Ordering::Acquire) {
                    thread::sleep(STALL_TICK);
                    let now = Instant::now();
                    let late = now.duration_since(last).saturating_sub(STALL_TICK);
                    if late >= STALL_KEPT {
                        gaps.lock().unwrap().push((now, late));
                    }
                    last = now;
                }
            })
        };
        Self {
            gaps,
            stop,
            ticker: Some(ticker),
        }
    }

    pub fn longest_since(&self, from: Instant) -> Duration {
        self.gaps
            .lock()
            .unwrap()
            .iter()
            .filter(|(end, _)| *end > from)
            .map(|(end, late)| (*late).min(end.duration_since(from)))
            .max()
            .unwrap_or_default()
    }
}

impl Drop for Stalls {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(ticker) = self.ticker.take() {
            let _ = ticker.join();
        }
    }
}

pub enum Timing {
    Kept,
    Stalled(String),
}

pub fn retry_stalled(attempts: usize, mut attempt: impl FnMut() -> Timing) {
    let mut stalled = Vec::new();
    for _ in 0..attempts {
        match attempt() {
            Timing::Kept => return,
            Timing::Stalled(why) => stalled.push(why),
        }
    }
    panic!("every attempt overran its limit while the test process stalled: {stalled:#?}");
}

pub fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

pub fn count(hay: &[u8], needle: &[u8]) -> usize {
    hay.windows(needle.len()).filter(|w| *w == needle).count()
}

pub fn bin() -> &'static str {
    static PROGRAM: OnceLock<String> = OnceLock::new();
    PROGRAM.get_or_init(|| {
        std::env::var("CARGO_BIN_EXE_metacodes-tui")
            .expect("cargo sets CARGO_BIN_EXE_metacodes-tui")
    })
}

pub fn manifest_dir() -> &'static Path {
    static DIR: OnceLock<PathBuf> = OnceLock::new();
    DIR.get_or_init(|| {
        PathBuf::from(
            std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"),
        )
    })
}

pub fn repo_root() -> PathBuf {
    manifest_dir()
        .ancestors()
        .nth(3)
        .expect("repo root")
        .to_path_buf()
}

pub fn which(program: &str) -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    let names = if cfg!(windows) {
        vec![format!("{program}.exe"), program.to_string()]
    } else {
        vec![program.to_string()]
    };
    std::env::split_paths(&path)
        .flat_map(|dir| names.iter().map(move |name| dir.join(name)))
        .find(|p| p.is_file())
}

pub fn key_records(records: &[&str]) -> Vec<u8> {
    records
        .iter()
        .flat_map(|record| format!("\x1b[{record}_").into_bytes())
        .collect()
}

pub fn typed_records(text: &str) -> Vec<u8> {
    let mut out = Vec::new();
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        let (vk, scan, unit) = match c {
            '\r' | '\n' => {
                if c == '\r' && chars.peek() == Some(&'\n') {
                    chars.next();
                }
                (13, 28, 13)
            }
            _ => (0, 0, c as u32),
        };
        for down in [1, 0] {
            out.extend(format!("\x1b[{vk};{scan};{unit};{down};0;1_").into_bytes());
        }
    }
    out
}

#[cfg(windows)]
pub fn burst(text: &str) -> Vec<u8> {
    typed_records(text)
}

#[cfg(not(windows))]
pub fn burst(text: &str) -> Vec<u8> {
    text.as_bytes().to_vec()
}

#[cfg(windows)]
pub fn bracketed_paste(text: &str) -> Vec<u8> {
    typed_records(text)
}

#[cfg(not(windows))]
pub fn bracketed_paste(text: &str) -> Vec<u8> {
    [b"\x1b[200~", text.as_bytes(), b"\x1b[201~"].concat()
}

pub fn stream_script(lines: usize) -> String {
    let mut s = String::from("user 开始流式输出\nassistant L000 第一行 first line\n");
    for i in 1..=lines {
        s.push_str(&format!(
            "stream \\nL{i:03} 第{i}行：中文 mixed English 内容，测试阅读位置 reading anchor {i}\n"
        ));
    }
    s
}

pub struct Driver {
    pub state: metacodes_tui::app::UiState,
    pub kernel: metacodes_tui::kernel::fake::FakeKernel,
    pub inbox: std::sync::Arc<std::sync::Mutex<Vec<metacodes_tui::kernel::KernelMsg>>>,
    pub quit: bool,
    pub terminal: Vec<metacodes_tui::app::Effect>,
}

impl Driver {
    pub fn new(script: &str, cols: u16, rows: u16, cwd: &Path) -> Self {
        use metacodes_tui::kernel::Kernel;
        use metacodes_tui::kernel::fake::{FakeKernel, Pace, Script};
        let inbox = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let sink_box = inbox.clone();
        let kernel = FakeKernel::new(
            Script::parse(script).expect("script"),
            Pace::Manual,
            std::sync::Arc::new(move |m| sink_box.lock().unwrap().push(m)),
        );
        let mut info = kernel.session_info();
        info.version = "0.0.0-test".into();
        info.cwd = std::fs::canonicalize(cwd)
            .unwrap_or_else(|_| cwd.to_path_buf())
            .display()
            .to_string();
        let mut state = metacodes_tui::app::UiState::new(info, cols, rows);
        state.debug_keys = true;
        state.answer_timing = metacodes_tui::app::gate::Timing::IMMEDIATE;
        Self {
            state,
            kernel,
            inbox,
            quit: false,
            terminal: Vec::new(),
        }
    }

    pub fn event(&mut self, event: metacodes_tui::app::Event) {
        let now = self.state.clock;
        let effects = metacodes_tui::app::dispatch(&mut self.state, event, now);
        self.apply(effects);
        self.drain();
    }

    pub fn advance(&mut self, steps: usize) {
        use metacodes_tui::kernel::Kernel;
        for _ in 0..steps {
            self.kernel.debug_advance();
            self.drain();
        }
    }

    pub fn drain(&mut self) {
        loop {
            let msgs: Vec<_> = std::mem::take(&mut *self.inbox.lock().unwrap());
            if msgs.is_empty() {
                return;
            }
            for msg in msgs {
                if !metacodes_tui::app::calls::for_current_session(&self.kernel, &msg) {
                    continue;
                }
                let now = self.state.clock;
                let effects = metacodes_tui::app::dispatch(
                    &mut self.state,
                    metacodes_tui::app::Event::Kernel(msg),
                    now,
                );
                self.apply(effects);
            }
        }
    }

    pub fn apply_effects(&mut self, effects: Vec<metacodes_tui::app::Effect>) {
        self.apply(effects);
    }

    fn apply(&mut self, effects: Vec<metacodes_tui::app::Effect>) {
        use metacodes_tui::app::Effect;
        use metacodes_tui::kernel::Kernel;
        for effect in effects {
            let effect =
                match metacodes_tui::app::attach::admit(&mut self.state, &self.kernel, effect) {
                    Ok(effect) => effect,
                    Err(fx) => {
                        self.apply(fx);
                        continue;
                    }
                };
            match effect {
                Effect::RunInput(text) => {
                    metacodes_tui::app::calls::prepare_turn(&mut self.state, &mut self.kernel);
                    if let Err(err) = self.kernel.run_input(&text) {
                        let now = self.state.clock;
                        let end = metacodes_tui::kernel::RunEnd::new(
                            metacodes_tui::kernel::RunOutcome::Failed,
                            Some(err),
                        );
                        let fx = metacodes_tui::app::dispatch(
                            &mut self.state,
                            metacodes_tui::app::Event::Kernel(
                                metacodes_tui::kernel::KernelMsg::RunEnded(end),
                            ),
                            now,
                        );
                        self.apply(fx);
                    }
                }
                Effect::RunMacro(text) => {
                    metacodes_tui::app::calls::prepare_turn(&mut self.state, &mut self.kernel);
                    if let Err(err) = self.kernel.run_macro(&text) {
                        let now = self.state.clock;
                        let end = metacodes_tui::kernel::RunEnd::new(
                            metacodes_tui::kernel::RunOutcome::Failed,
                            Some(err),
                        );
                        let fx = metacodes_tui::app::dispatch(
                            &mut self.state,
                            metacodes_tui::app::Event::Kernel(
                                metacodes_tui::kernel::KernelMsg::RunEnded(end),
                            ),
                            now,
                        );
                        self.apply(fx);
                    }
                }
                Effect::SubmitInput { local, text } => {
                    let submitted = self.kernel.submit_input(&text);
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::oversize::submitted(local, submitted),
                        now,
                    );
                    self.apply(fx);
                }
                Effect::SetPermissionMode(mode) => {
                    let result = self.kernel.set_permission_mode(&mode);
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::PermissionModeSet { mode, result },
                        now,
                    );
                    self.apply(fx);
                }
                Effect::Feedback(job) => {
                    if let Some(event) =
                        metacodes_tui::app::feedback::perform(&mut self.kernel, job)
                    {
                        let now = self.state.clock;
                        let fx = metacodes_tui::app::dispatch(&mut self.state, event, now);
                        self.apply(fx);
                    }
                }
                Effect::TerminalSetup(args) => {
                    let mut full = vec!["terminal-setup".to_string()];
                    full.extend(args);
                    let root = metacodes_tui::kernel::Kernel::state_root(&self.kernel);
                    let result =
                        metacodes_tui::kernel::run_cli(&mut self.kernel, &full, root.as_deref());
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::TerminalSetupDone(result),
                        now,
                    );
                    self.apply(fx);
                }
                Effect::AskNewlineState => {
                    let root = metacodes_tui::kernel::Kernel::state_root(&self.kernel);
                    let answer = metacodes_tui::commands::terminal_setup::newline_state(
                        &mut self.kernel,
                        root.as_deref(),
                    );
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::NewlineState(answer),
                        now,
                    );
                    self.apply(fx);
                }
                Effect::RunShell(command) => {
                    if let Err(err) = self.kernel.start_shell(&command) {
                        let now = self.state.clock;
                        let fx = metacodes_tui::app::dispatch(
                            &mut self.state,
                            metacodes_tui::app::Event::ShellDone(Err(err)),
                            now,
                        );
                        self.apply(fx);
                    }
                }
                Effect::PersistAllowRule { places, rule } => {
                    let result = metacodes_tui::app::settings::add_allow_rule(&places, &rule)
                        .map(|p| p.display().to_string())
                        .map_err(|e| e.to_string());
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::AllowRulePersisted(result),
                        now,
                    );
                    self.apply(fx);
                }
                Effect::FetchAgentOutput(id) => {
                    let text = self.kernel.agent_output(&id);
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::AgentOutput { id, text },
                        now,
                    );
                    self.apply(fx);
                }
                Effect::Kernel(ask) => {
                    if metacodes_tui::app::calls::starts_turn(&ask) {
                        metacodes_tui::app::calls::prepare_turn(&mut self.state, &mut self.kernel);
                    }
                    let event = metacodes_tui::app::calls::perform(&mut self.kernel, ask);
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(&mut self.state, event, now);
                    self.apply(fx);
                }
                Effect::AfterFrame(inner) => self.apply(vec![*inner]),
                Effect::RunFinished => {
                    if let Some(event) = metacodes_tui::app::calls::finish_run(&mut self.kernel) {
                        let now = self.state.clock;
                        let fx = metacodes_tui::app::dispatch(&mut self.state, event, now);
                        self.apply(fx);
                    }
                }
                Effect::InterviewFinished => self.kernel.interview_finished(),
                Effect::CompactFinished => self.kernel.compact_finished(),
                Effect::ShellFinished => self.kernel.shell_finished(),
                Effect::MarkUnbound(why) => self.kernel.mark_unbound(&why),
                Effect::RefreshOpenRouter(trigger) => {
                    let started = self.kernel.refresh_openrouter(trigger.when());
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::OpenRouterStarted(started),
                        now,
                    );
                    self.apply(fx);
                }
                Effect::RefreshOffers => {
                    let asked = self.kernel.refresh_offers();
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::OffersAsked(asked),
                        now,
                    );
                    self.apply(fx);
                }
                Effect::LoadOffers => {
                    let json = self.kernel.model_offers();
                    let readiness = self.kernel.readiness();
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::Offers(json, readiness),
                        now,
                    );
                    self.apply(fx);
                }
                Effect::SelectOffer(commit) => {
                    let result = self
                        .kernel
                        .select_offer(&commit)
                        .map(|()| metacodes_tui::app::calls::bound_route(&self.kernel));
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::ModelSelected { commit, result },
                        now,
                    );
                    self.apply(fx);
                }
                Effect::TakeDue => {
                    let result = self.kernel.take_due();
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::CronDue(result),
                        now,
                    );
                    self.apply(fx);
                }
                Effect::StopWakeup => {
                    let result = metacodes_tui::kernel::stop_wakeup(&mut self.kernel);
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::WakeupStopped(result),
                        now,
                    );
                    self.apply(fx);
                }
                Effect::KillBackground => {
                    let result = self.kernel.kill_background_jobs();
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::BackgroundKilled(result),
                        now,
                    );
                    self.apply(fx);
                }
                Effect::StopAgent { id, desc } => {
                    let result = self.kernel.cancel_agent(&id);
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::AgentStopped { desc, result },
                        now,
                    );
                    self.apply(fx);
                }
                Effect::UpdatePermissionRules { places, session } => {
                    let rules = metacodes_tui::app::settings::merged(&places, &session);
                    let result = self.kernel.update_permission_rules(&rules);
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::PermissionRulesUpdated(result),
                        now,
                    );
                    self.apply(fx);
                }
                Effect::Abort => self.kernel.abort(),
                Effect::Answer(r) => self.kernel.answer(r),
                Effect::NewSession => {
                    let result = self.kernel.new_session();
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(
                        &mut self.state,
                        metacodes_tui::app::Event::SessionCleared(result),
                        now,
                    );
                    self.apply(fx);
                }
                Effect::ListAllSessions { seq, query } => {
                    self.kernel.start_all_sessions_list(seq, &query);
                    self.drain();
                }
                Effect::SwitchFolder {
                    folder,
                    folder_label,
                    target,
                } => {
                    let event = metacodes_tui::app::calls::perform_switch_folder(
                        &self.state,
                        &mut self.kernel,
                        &folder,
                        folder_label,
                        target,
                    );
                    let now = self.state.clock;
                    let fx = metacodes_tui::app::dispatch(&mut self.state, event, now);
                    self.apply(fx);
                }
                Effect::PollEvents => {
                    let _ = self.kernel.poll_events();
                }
                Effect::Share(act) => {
                    if let Some(event) = metacodes_tui::app::attach::perform(&mut self.kernel, act)
                    {
                        let now = self.state.clock;
                        let fx = metacodes_tui::app::dispatch(&mut self.state, event, now);
                        self.apply(fx);
                    }
                }
                Effect::KernelAdvance => {
                    self.kernel.debug_advance();
                }
                Effect::RefreshTasks => {
                    if let Some(json) = self.kernel.list_tasks() {
                        let now = self.state.clock;
                        let fx = metacodes_tui::app::dispatch(
                            &mut self.state,
                            metacodes_tui::app::Event::TaskList(json),
                            now,
                        );
                        self.apply(fx);
                    }
                }
                Effect::Quit => self.quit = true,
                Effect::Suspend
                | Effect::ExternalEdit { .. }
                | Effect::CopySelection(_)
                | Effect::CopyText(_)
                | Effect::PasteClipboard
                | Effect::OpenUrl(_) => self.terminal.push(effect),
                Effect::Redraw
                | Effect::RedrawNow
                | Effect::ClearAndRedraw
                | Effect::WriteStderr(_)
                | Effect::Panic => {}
            }
            if let Some(bound) = self.kernel.take_rebound_skills() {
                let now = self.state.clock;
                let fx = metacodes_tui::app::dispatch(
                    &mut self.state,
                    metacodes_tui::app::Event::SkillsBound(bound),
                    now,
                );
                self.apply(fx);
            }
        }
        self.kernel
            .set_pending_input(self.state.queued.iter().any(|q| !q.sent));
    }

    pub fn notice(&self) -> Option<String> {
        self.state.above_box_notice().map(|n| n.text.into_owned())
    }

    pub fn rows(&self) -> Vec<String> {
        let mut rows = self.screen_rows();
        if self.state.viewer.is_none() {
            let areas = metacodes_tui::view::layout(&self.state);
            let bottom = if areas.dialog.height > 0 {
                areas.dialog.bottom()
            } else {
                areas.status.bottom()
            };
            rows.truncate(bottom as usize);
        }
        rows
    }

    pub fn screen_rows(&self) -> Vec<String> {
        use ratatui::{Terminal, backend::TestBackend};
        let (cols, rows) = (self.state.width, self.state.height);
        let mut term = Terminal::new(TestBackend::new(cols, rows)).unwrap();
        term.draw(|f| metacodes_tui::view::render(&self.state, f))
            .unwrap();
        let buf = term.backend().buffer().clone();
        (0..rows)
            .map(|y| {
                let mut line = String::new();
                let mut skip = 0;
                for x in 0..cols {
                    if skip > 0 {
                        skip -= 1;
                        continue;
                    }
                    let sym = buf[(x, y)].symbol();
                    line.push_str(sym);
                    skip = unicode_width::UnicodeWidthStr::width(sym).saturating_sub(1);
                }
                line.trim_end().to_string()
            })
            .collect()
    }
}

pub fn drive(
    script: &str,
    cols: u16,
    rows: u16,
    steps: usize,
    cwd: &Path,
) -> metacodes_tui::app::UiState {
    let mut d = Driver::new(script, cols, rows, cwd);
    d.advance(steps);
    d.state
}

pub fn joined_emoji(grapheme: &str) -> bool {
    grapheme.chars().count() > 1
        && grapheme
            .chars()
            .any(|c| matches!(c as u32, 0x200D | 0xFE0F | 0x1F3FB..=0x1F3FF | 0x1F1E6..=0x1F1FF))
}

pub fn moves_after_joined_emoji(raw: &[u8]) -> Vec<String> {
    use unicode_segmentation::UnicodeSegmentation;
    let text = String::from_utf8_lossy(raw);
    let chars: Vec<char> = text.chars().collect();
    let mut printed = String::new();
    let mut offenses = Vec::new();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if c != '\x1b' {
            if !c.is_control() {
                printed.push(c);
            }
            i += 1;
            continue;
        }
        let Some(&kind) = chars.get(i + 1) else {
            break;
        };
        let mut j = i + 2;
        match kind {
            '[' => {
                while j < chars.len() && !('\x40'..='\x7e').contains(&chars[j]) {
                    j += 1;
                }
                let final_byte = chars.get(j).copied().unwrap_or('\0');
                j += 1;
                if final_byte == 'K' {
                    printed.clear();
                }
                if matches!(final_byte, 'H' | 'f' | 'G' | 'A' | 'B' | 'C' | 'D' | 'd') {
                    if let Some(last) = printed.graphemes(true).next_back()
                        && joined_emoji(last)
                    {
                        let seq: String = chars[i..j].iter().collect();
                        offenses.push(format!("{last}{}", seq.replace('\x1b', "ESC")));
                    }
                    printed.clear();
                }
            }
            ']' | 'P' | '_' | '^' | 'X' => {
                while j < chars.len() {
                    if chars[j] == '\x07' {
                        j += 1;
                        break;
                    }
                    if chars[j] == '\x1b' && chars.get(j + 1) == Some(&'\\') {
                        j += 2;
                        break;
                    }
                    j += 1;
                }
            }
            _ => {}
        }
        i = j;
    }
    offenses
}
