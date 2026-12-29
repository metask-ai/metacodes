#![allow(dead_code)]

pub mod session_files;

use std::collections::VecDeque;
use std::io::BufRead;
use std::io::BufReader;
use std::io::Read;
use std::io::Write;
use std::net::TcpListener;
use std::net::TcpStream;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::Condvar;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;
use std::time::Instant;

use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::KernelSink;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::Slot;
use metacodes_tui::kernel::real::RealConfig;
use serde_json::Value;
use serde_json::json;

pub const TIMEOUT: Duration = Duration::from_secs(20);

#[derive(Debug, Clone)]
pub enum Step {
    Text(String),
    Usage(u64, String),
    Tool(String, Value),
    Tools(Vec<(String, Value)>),
    Json(String),
    LateJson(std::time::Duration, String),
    Stall(String),
    Status(u16, String),
    StatusWith(u16, String, String),
    Cut(String),
    Thinking(String, String),
    After(std::time::Duration, Box<Step>),
    Gated(Gate, Box<Step>),
}

#[derive(Debug, Clone, Default)]
pub struct Gate(Arc<(Mutex<GateState>, Condvar)>);

#[derive(Debug, Default)]
struct GateState {
    arrived: bool,
    open: bool,
    released: bool,
}

impl Gate {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn open(&self) {
        let (state, changed) = &*self.0;
        state.lock().unwrap().open = true;
        changed.notify_all();
    }

    pub fn released(&self) -> bool {
        self.0.0.lock().unwrap().released
    }

    pub fn wait_arrived(&self) {
        let (state, changed) = &*self.0;
        let guard = state.lock().unwrap();
        let (_guard, waited) = changed
            .wait_timeout_while(guard, TIMEOUT, |s| !s.arrived)
            .unwrap();
        assert!(!waited.timed_out(), "no request reached the gate");
    }

    fn pass(&self, stop: &AtomicBool) {
        let (state, changed) = &*self.0;
        let mut guard = state.lock().unwrap();
        guard.arrived = true;
        changed.notify_all();
        let deadline = Instant::now() + TIMEOUT;
        while !guard.open && !stop.load(Ordering::SeqCst) && Instant::now() < deadline {
            guard = changed
                .wait_timeout(guard, Duration::from_millis(20))
                .unwrap()
                .0;
        }
        guard.released = true;
        changed.notify_all();
    }
}

pub struct MockProvider {
    pub url: String,
    pub requests: Arc<Mutex<Vec<Value>>>,
    raw: Arc<Mutex<Vec<Vec<u8>>>>,
    pub heads: Arc<Mutex<Vec<Head>>>,
    stop: Arc<AtomicBool>,
}

#[derive(Debug, Clone, Default)]
pub struct Head {
    pub path: String,
    pub headers: Vec<(String, String)>,
}

impl Head {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }
}

impl MockProvider {
    pub fn start(script: Vec<Step>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock provider");
        let url = format!("http://{}/v1/messages", listener.local_addr().unwrap());
        let requests = Arc::new(Mutex::new(Vec::new()));
        let raw = Arc::new(Mutex::new(Vec::new()));
        let heads = Arc::new(Mutex::new(Vec::new()));
        let script = Arc::new(Mutex::new(VecDeque::from(script)));
        let stop = Arc::new(AtomicBool::new(false));
        let (reqs, bytes, seen, stop_flag) =
            (requests.clone(), raw.clone(), heads.clone(), stop.clone());
        thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { break };
                let (reqs, bytes, seen, script, stop_flag) = (
                    reqs.clone(),
                    bytes.clone(),
                    seen.clone(),
                    script.clone(),
                    stop_flag.clone(),
                );
                thread::spawn(move || serve(stream, reqs, bytes, seen, script, stop_flag));
            }
        });
        MockProvider {
            url,
            requests,
            raw,
            heads,
            stop,
        }
    }

    pub fn bodies(&self) -> Vec<Value> {
        self.requests.lock().unwrap().clone()
    }

    pub fn raw_bodies(&self) -> Vec<Vec<u8>> {
        self.raw.lock().unwrap().clone()
    }

    pub fn seen(&self) -> Vec<Head> {
        self.heads.lock().unwrap().clone()
    }

    pub fn origin(&self) -> String {
        self.url.trim_end_matches("/v1/messages").to_string()
    }
}

impl Drop for MockProvider {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
    }
}

fn serve(
    stream: TcpStream,
    requests: Arc<Mutex<Vec<Value>>>,
    raw: Arc<Mutex<Vec<Vec<u8>>>>,
    heads: Arc<Mutex<Vec<Head>>>,
    script: Arc<Mutex<VecDeque<Step>>>,
    stop: Arc<AtomicBool>,
) {
    let _ = stream.set_read_timeout(Some(TIMEOUT));
    let mut writer = stream.try_clone().expect("clone stream");
    let mut reader = BufReader::new(stream);
    loop {
        let Some((head, body)) = read_request(&mut reader) else {
            return;
        };
        let is_chat_completions = head.path.ends_with("/v1/chat/completions");
        heads.lock().unwrap().push(head);
        let index = {
            let mut reqs = requests.lock().unwrap();
            reqs.push(serde_json::from_slice(&body).unwrap_or(Value::Null));
            raw.lock().unwrap().push(body);
            reqs.len()
        };
        let step = script
            .lock()
            .unwrap()
            .pop_front()
            .unwrap_or_else(|| Step::Text("script exhausted".into()));
        let step = match step {
            Step::After(delay, step) => {
                std::thread::sleep(delay);
                *step
            }
            Step::Gated(gate, step) => {
                gate.pass(&stop);
                *step
            }
            step => step,
        };
        match step {
            Step::After(..) | Step::Gated(..) => {}
            Step::Usage(input, text) => {
                write_sse(&mut writer, &usage_text_events(index, input, &text));
            }
            Step::Text(text) => {
                if is_chat_completions {
                    write_sse(&mut writer, &openai_text_events(index, &text));
                } else {
                    write_sse(&mut writer, &text_events(index, &text));
                }
            }
            Step::Tool(name, input) => {
                write_sse(&mut writer, &tool_events(index, &[(name, input)]))
            }
            Step::Tools(calls) => write_sse(&mut writer, &tool_events(index, &calls)),
            Step::LateJson(delay, body) => {
                std::thread::sleep(delay);
                let head = format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n",
                    body.len()
                );
                let _ = writer.write_all(head.as_bytes());
                let _ = writer.write_all(body.as_bytes());
                let _ = writer.flush();
            }
            Step::Json(body) => {
                let head = format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n",
                    body.len()
                );
                let _ = writer.write_all(head.as_bytes());
                let _ = writer.write_all(body.as_bytes());
                let _ = writer.flush();
            }
            Step::Stall(text) => {
                stall(&mut writer, index, &text, &stop);
                return;
            }
            Step::Status(code, body) => {
                let head = format!(
                    "HTTP/1.1 {code} Mock\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n",
                    body.len()
                );
                let _ = writer.write_all(head.as_bytes());
                let _ = writer.write_all(body.as_bytes());
                let _ = writer.flush();
            }
            Step::StatusWith(code, extra, body) => {
                let head = format!(
                    "HTTP/1.1 {code} Mock\r\ncontent-type: application/json\r\n{extra}\r\ncontent-length: {}\r\n\r\n",
                    body.len()
                );
                let _ = writer.write_all(head.as_bytes());
                let _ = writer.write_all(body.as_bytes());
                let _ = writer.flush();
            }
            Step::Thinking(thinking, text) => {
                write_sse(&mut writer, &thinking_events(index, &thinking, &text))
            }
            Step::Cut(text) => {
                let mut events = vec![start(index)];
                events.extend(text_block(&text));
                let body = sse(&events);
                let head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n";
                let _ = writer.write_all(head.as_bytes());
                let _ = writer.write_all(format!("{:x}\r\n{body}\r\n", body.len()).as_bytes());
                let _ = writer.flush();
                let _ = writer.shutdown(std::net::Shutdown::Both);
                return;
            }
        }
    }
}

fn read_request(reader: &mut BufReader<TcpStream>) -> Option<(Head, Vec<u8>)> {
    let mut length = None;
    let mut chunked = false;
    let mut first = true;
    let mut head = Head::default();
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).ok()? == 0 {
            return None;
        }
        let line = line.trim_end();
        if first {
            first = false;
            head.path = line.split(' ').nth(1).unwrap_or_default().to_string();
            continue;
        }
        if line.is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':') {
            head.headers
                .push((name.trim().to_string(), value.trim().to_string()));
        }
        let lower = line.to_ascii_lowercase();
        if let Some(v) = lower.strip_prefix("content-length:") {
            length = v.trim().parse::<usize>().ok();
        }
        if lower.starts_with("transfer-encoding:") && lower.contains("chunked") {
            chunked = true;
        }
    }
    if chunked {
        let mut body = Vec::new();
        loop {
            let mut size = String::new();
            reader.read_line(&mut size).ok()?;
            let n = usize::from_str_radix(size.trim(), 16).ok()?;
            let mut chunk = vec![0; n + 2];
            reader.read_exact(&mut chunk).ok()?;
            if n == 0 {
                return Some((head, body));
            }
            body.extend_from_slice(&chunk[..n]);
        }
    }
    let mut body = vec![0; length.unwrap_or(0)];
    reader.read_exact(&mut body).ok()?;
    Some((head, body))
}

fn sse(events: &[(&str, Value)]) -> String {
    events
        .iter()
        .map(|(name, data)| format!("event: {name}\ndata: {data}\n\n"))
        .collect()
}

fn start(index: usize) -> (&'static str, Value) {
    start_with(index, 11)
}

fn start_with(index: usize, input_tokens: u64) -> (&'static str, Value) {
    (
        "message_start",
        json!({"type": "message_start", "message": {
            "id": format!("msg_{index}"), "type": "message", "role": "assistant",
            "model": "mock-model", "content": [], "stop_reason": null,
            "stop_sequence": null, "usage": {"input_tokens": input_tokens, "output_tokens": 1}}}),
    )
}

fn text_block(text: &str) -> Vec<(&'static str, Value)> {
    vec![
        (
            "content_block_start",
            json!({"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
        ),
        (
            "content_block_delta",
            json!({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}),
        ),
    ]
}

fn finish(stop_reason: &str) -> Vec<(&'static str, Value)> {
    vec![
        (
            "message_delta",
            json!({"type": "message_delta", "delta": {"stop_reason": stop_reason, "stop_sequence": null}, "usage": {"output_tokens": 7}}),
        ),
        ("message_stop", json!({"type": "message_stop"})),
    ]
}

fn usage_text_events(index: usize, input_tokens: u64, text: &str) -> String {
    let mut events = vec![start_with(index, input_tokens)];
    events.extend(text_block(text));
    events.push((
        "content_block_stop",
        json!({"type": "content_block_stop", "index": 0}),
    ));
    events.extend(finish("end_turn"));
    sse(&events)
}

fn text_events(index: usize, text: &str) -> String {
    let mut events = vec![start(index)];
    events.extend(text_block(text));
    events.push((
        "content_block_stop",
        json!({"type": "content_block_stop", "index": 0}),
    ));
    events.extend(finish("end_turn"));
    sse(&events)
}

fn thinking_events(index: usize, thinking: &str, text: &str) -> String {
    let mut events = vec![
        start(index),
        (
            "content_block_start",
            json!({"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}}),
        ),
        (
            "content_block_delta",
            json!({"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": thinking}}),
        ),
        (
            "content_block_delta",
            json!({"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "c2lnbmVk"}}),
        ),
        (
            "content_block_stop",
            json!({"type": "content_block_stop", "index": 0}),
        ),
        (
            "content_block_start",
            json!({"type": "content_block_start", "index": 1, "content_block": {"type": "text", "text": ""}}),
        ),
        (
            "content_block_delta",
            json!({"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": text}}),
        ),
        (
            "content_block_stop",
            json!({"type": "content_block_stop", "index": 1}),
        ),
    ];
    events.extend(finish("end_turn"));
    sse(&events)
}

fn openai_text_events(index: usize, text: &str) -> String {
    let first = json!({
        "id": format!("chatcmpl_{index}"),
        "object": "chat.completion.chunk",
        "choices": [{
            "index": 0,
            "delta": {"role": "assistant", "content": text},
            "finish_reason": null,
        }]
    });
    let last = json!({
        "id": format!("chatcmpl_{index}"),
        "object": "chat.completion.chunk",
        "choices": [{
            "index": 0,
            "delta": {},
            "finish_reason": "stop",
        }]
    });
    format!("data: {first}\n\ndata: {last}\n\ndata: [DONE]\n\n")
}

fn tool_events(index: usize, calls: &[(String, Value)]) -> String {
    let mut events = vec![start(index)];
    for (block, (name, input)) in calls.iter().enumerate() {
        let id = if calls.len() == 1 {
            format!("toolu_{index}")
        } else {
            format!("toolu_{index}_{block}")
        };
        events.push((
            "content_block_start",
            json!({"type": "content_block_start", "index": block, "content_block": {
                "type": "tool_use", "id": id, "name": name, "input": {}}}),
        ));
        events.push((
            "content_block_delta",
            json!({"type": "content_block_delta", "index": block, "delta": {
                "type": "input_json_delta", "partial_json": input.to_string()}}),
        ));
        events.push((
            "content_block_stop",
            json!({"type": "content_block_stop", "index": block}),
        ));
    }
    events.extend(finish("tool_use"));
    sse(&events)
}

fn write_sse(writer: &mut TcpStream, body: &str) {
    let head = format!(
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {}\r\n\r\n",
        body.len()
    );
    let _ = writer.write_all(head.as_bytes());
    let _ = writer.write_all(body.as_bytes());
    let _ = writer.flush();
}

fn stall(writer: &mut TcpStream, index: usize, text: &str, stop: &AtomicBool) {
    let mut events = vec![start(index)];
    events.extend(text_block(text));
    let body = sse(&events);
    let head =
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n";
    let _ = writer.write_all(head.as_bytes());
    let _ = writer.write_all(format!("{:x}\r\n{body}\r\n", body.len()).as_bytes());
    let _ = writer.flush();
    let deadline = Instant::now() + TIMEOUT;
    while !stop.load(Ordering::SeqCst) && Instant::now() < deadline {
        if writer.write_all(b"").is_err() {
            return;
        }
        thread::sleep(Duration::from_millis(20));
    }
}

pub struct Inbox {
    rx: mpsc::Receiver<KernelMsg>,
    pub seen: Vec<KernelMsg>,
}

pub fn channel_sink() -> (KernelSink, Inbox) {
    let (tx, rx) = mpsc::channel();
    let tx = Mutex::new(tx);
    let sink: KernelSink = Arc::new(move |msg| {
        let _ = tx.lock().unwrap().send(msg);
    });
    (
        sink,
        Inbox {
            rx,
            seen: Vec::new(),
        },
    )
}

impl Inbox {
    pub fn drain(&mut self) -> &[KernelMsg] {
        while let Ok(msg) = self.rx.try_recv() {
            self.seen.push(msg);
        }
        &self.seen
    }

    pub fn wait_for<F: Fn(&KernelMsg) -> bool>(&mut self, pred: F) -> KernelMsg {
        let deadline = Instant::now() + TIMEOUT;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            match self.rx.recv_timeout(left) {
                Ok(msg) => {
                    self.seen.push(msg.clone());
                    if pred(&msg) {
                        return msg;
                    }
                }
                Err(_) => panic!("timed out; saw {:#?}", self.seen),
            }
        }
    }
}

pub struct Sandbox {
    pub dir: tempfile::TempDir,
    pub state: PathBuf,
    pub workspace: PathBuf,
}

#[cfg(not(windows))]
pub const SYSTEM_PATH: &str = "/usr/bin:/bin:/usr/sbin:/sbin";
#[cfg(windows)]
pub const SYSTEM_PATH: &str = r"C:\Windows\System32;C:\Windows;C:\Windows\System32\WindowsPowerShell\v1.0;C:\Program Files\Git\cmd";

pub const PATH_SEPARATOR: &str = if cfg!(windows) { ";" } else { ":" };

pub fn exe(name: &str) -> String {
    format!("{name}{}", std::env::consts::EXE_SUFFIX)
}

pub fn search_path_with(first: &std::path::Path) -> String {
    format!("{}{PATH_SEPARATOR}{SYSTEM_PATH}", first.display())
}

pub fn bundle_bin() -> PathBuf {
    std::env::var_os("METASK_AGENTCORE_BUNDLE_DIR")
        .map(PathBuf::from)
        .or_else(|| option_env!("METASK_AGENTCORE_BUNDLE_DIR").map(PathBuf::from))
        .expect("METASK_AGENTCORE_BUNDLE_DIR names the kernel bundle")
        .join("bin")
}

pub fn sh_command(script_args: &[String]) -> (String, Vec<String>) {
    if cfg!(windows) {
        let busybox = bundle_bin().join(exe("busybox"));
        assert!(
            busybox.is_file(),
            "{} runs the POSIX shell scripts on Windows",
            busybox.display()
        );
        let mut args = vec!["sh".to_string()];
        args.extend(script_args.iter().cloned());
        (busybox.display().to_string(), args)
    } else {
        ("/bin/sh".to_string(), script_args.to_vec())
    }
}

pub fn bundle_tools_env() -> Vec<(String, String)> {
    let bin = bundle_bin();
    let helper = bin.join(exe("metacodes-fs-helper"));
    let mut env = vec![("RG_BIN".into(), bin.join(exe("rg")).display().to_string())];
    if helper.is_file() {
        env.push((
            "METACODES_SANDBOX_HELPER".into(),
            helper.display().to_string(),
        ));
    }
    env.push(("PATH".into(), SYSTEM_PATH.into()));
    env
}

pub fn teamwork_unavailable() -> Option<&'static str> {
    if cfg!(windows) {
        return Some("teamwork does not run on Windows (packages/teamwork/src/manager.zig)");
    }
    if !cfg!(target_os = "linux") {
        return None;
    }
    let found = std::env::var_os("METACODES_BWRAP").is_some()
        || ["/usr/bin/bwrap", "/bin/bwrap"]
            .iter()
            .any(|p| std::path::Path::new(p).exists());
    (!found).then_some(
        "teamwork needs bubblewrap at /usr/bin/bwrap, /bin/bwrap or $METACODES_BWRAP on Linux",
    )
}

pub fn skip_without_teamwork_host() -> bool {
    match teamwork_unavailable() {
        Some(why) => {
            record_skip(SkipKind::Environment, why);
            true
        }
        None => false,
    }
}

struct ProcessRoot {
    _dir: tempfile::TempDir,
    state: PathBuf,
}

static PROCESS_ROOT: OnceLock<ProcessRoot> = OnceLock::new();

fn process_root() -> &'static ProcessRoot {
    PROCESS_ROOT.get_or_init(|| {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = metacodes_tui::kernel::real_path(dir.path()).expect("canonical tempdir");
        let state = root.join("state");
        let home = root.join("home");
        for d in [&state, &home] {
            std::fs::create_dir_all(d).expect("mkdir");
        }
        unsafe {
            std::env::set_var("HOME", &home);
            for (key, value) in bundle_tools_env() {
                std::env::set_var(key, value);
            }
            for key in ["METACODES_HOME", "METACODES_LOG", "METACODES_LOG_FILE"] {
                std::env::remove_var(key);
            }
        }
        ProcessRoot { _dir: dir, state }
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SkipKind {
    Revision,
    Version,
    Environment,
}

impl SkipKind {
    pub fn label(self) -> &'static str {
        match self {
            SkipKind::Revision => "revision",
            SkipKind::Version => "version",
            SkipKind::Environment => "environment",
        }
    }
}

pub const SKIP_LOG_ENV: &str = "METACODES_TUI_SKIP_LOG";

pub fn skip_log_line(kind: SkipKind, test: &str, why: &str) -> String {
    let flat = |text: &str| text.replace(['\t', '\n', '\r'], " ");
    format!("{}\t{}\t{}\n", kind.label(), flat(test), flat(why))
}

pub fn record_skip(kind: SkipKind, why: &str) {
    eprintln!("skipped: {why}");
    let Some(path) = std::env::var_os(SKIP_LOG_ENV) else {
        return;
    };
    let current = thread::current();
    let test = current.name().unwrap_or("unnamed test");
    let line = skip_log_line(kind, test, why);
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
        .unwrap_or_else(|e| panic!("open the skip log {}: {e}", PathBuf::from(&path).display()));
    file.write_all(line.as_bytes())
        .unwrap_or_else(|e| panic!("write the skip log: {e}"));
}

pub fn abi_revision_from_bindings(raw_rs: &str) -> u32 {
    raw_rs
        .lines()
        .find_map(|line| line.strip_prefix("pub const METASK_AGENTCORE_ABI_REVISION: u32 = "))
        .and_then(|rest| rest.trim_end_matches(';').parse().ok())
        .expect("METASK_AGENTCORE_ABI_REVISION in the Rust bindings")
}

pub fn tree_abi_revision() -> u32 {
    abi_revision_from_bindings(include_str!("../../../../../sdk/rust/src/raw.rs"))
}

pub fn skips_for_abi_revision(needed: u32, linked: u32, tree: u32) -> Result<bool, String> {
    if needed > tree {
        return Err(format!(
            "this test needs ABI revision {needed}, newer than this tree's {tree}; it would skip on every kernel, this tree's included"
        ));
    }
    Ok(linked < needed)
}

pub fn skip_below_abi_revision(revision: u32) -> bool {
    let linked = metacodes_tui::kernel::real::ABI_REVISION;
    match skips_for_abi_revision(revision, linked, tree_abi_revision()) {
        Err(why) => panic!("{why}"),
        Ok(false) => false,
        Ok(true) => {
            record_skip(
                SkipKind::Revision,
                &format!("the linked kernel has ABI revision {linked}, this test needs {revision}"),
            );
            true
        }
    }
}

pub fn skip_below_kernel_version(min: (u32, u32, u32), needs: &str) -> bool {
    let version = metacodes_tui::kernel::real::BUNDLE_VERSION;
    let core = version.split(['-', '+']).next().unwrap_or(version);
    let parts: Vec<u32> = core.split('.').filter_map(|s| s.parse().ok()).collect();
    if matches!(parts.as_slice(), [maj, minor, patch] if (*maj, *minor, *patch) >= min) {
        return false;
    }
    let tree = include_str!("../../../../../sdk/VERSION").trim();
    let linked = version.split('+').next().unwrap_or(version);
    assert_ne!(
        linked, tree,
        "AgentCore {version} is this tree's own kernel; a test that needs {needs} must run on it, not skip"
    );
    record_skip(
        SkipKind::Version,
        &format!("AgentCore {version} predates {needs}"),
    );
    true
}

pub fn sandbox() -> Sandbox {
    let state = process_root().state.clone();
    let dir = tempfile::tempdir().expect("tempdir");
    let workspace = metacodes_tui::kernel::real_path(dir.path())
        .expect("canonical tempdir")
        .join("work");
    std::fs::create_dir_all(&workspace).expect("mkdir");
    Sandbox {
        dir,
        state,
        workspace,
    }
}

pub fn config(sandbox: &Sandbox, provider: &MockProvider) -> RealConfig {
    let mut cfg = RealConfig::new(
        sandbox.state.clone(),
        sandbox.workspace.clone(),
        provider.url.clone(),
        "mock-model".into(),
    );
    cfg.api_key = metacodes_tui::route::Secret::new("test-key");
    cfg
}

pub fn run_on_big_stack<F: FnOnce() + Send + 'static>(body: F) {
    thread::Builder::new()
        .stack_size(64 * 1024 * 1024)
        .spawn(body)
        .expect("spawn test thread")
        .join()
        .expect("test thread panicked");
}

pub fn user_texts(body: &Value) -> Vec<String> {
    let mut out = Vec::new();
    for message in body["messages"].as_array().into_iter().flatten() {
        collect_text(&message["content"], &mut out);
    }
    out
}

fn collect_text(content: &Value, out: &mut Vec<String>) {
    match content {
        Value::String(s) => out.push(s.clone()),
        Value::Array(blocks) => {
            for block in blocks {
                if let Some(t) = block.get("text").and_then(Value::as_str) {
                    out.push(t.to_string());
                }
                if let Some(c) = block.get("content") {
                    collect_text(c, out);
                }
            }
        }
        _ => {}
    }
}

pub fn last_constraints(kernel: &metacodes_tui::kernel::real::RealKernel) -> serde_json::Value {
    serde_json::from_str(kernel.last_run_constraints().expect("a run was started")).unwrap()
}

pub fn prompt_constraints() -> serde_json::Value {
    serde_json::json!({
        "journal": true,
        "project_rules": true,
        "policy": { "stall_gate": { "mode": "enforce" } },
    })
}

pub fn skill_constraints() -> serde_json::Value {
    serde_json::json!({
        "journal": true,
        "project_rules": true,
        "policy": { "stall_gate": null },
    })
}

pub fn macro_constraints() -> serde_json::Value {
    serde_json::json!({
        "journal": true,
        "project_rules": true,
        "policy": { "stall_gate": null },
    })
}

pub const LOOPBACK_ORIGIN_PREFIX: &str = "http://127.0.0.1:";

pub fn closed_loopback_origin() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind a loopback port");
    let port = listener.local_addr().expect("loopback address").port();
    drop(listener);
    format!("{LOOPBACK_ORIGIN_PREFIX}{port}")
}

pub struct SiteEnv {
    saved: Vec<(&'static str, Option<std::ffi::OsString>)>,
}

impl SiteEnv {
    pub fn loopback(site: &str, gateway: &str, openrouter: &str) -> Self {
        let wanted = [
            ("METASK_SITE_URL", site),
            ("METASK_GATEWAY_URL", gateway),
            ("METACODES_OPENROUTER_URL", openrouter),
        ];
        for (name, value) in wanted {
            assert!(
                value.starts_with(LOOPBACK_ORIGIN_PREFIX),
                "{name} must name 127.0.0.1 in a test, not {value}"
            );
        }
        let mut saved = Vec::new();
        for (name, value) in wanted {
            saved.push((name, std::env::var_os(name)));
            unsafe { std::env::set_var(name, value) };
        }
        SiteEnv { saved }
    }
}

impl Drop for SiteEnv {
    fn drop(&mut self) {
        for (name, value) in self.saved.drain(..) {
            match value {
                Some(value) => unsafe { std::env::set_var(name, value) },
                None => unsafe { std::env::remove_var(name) },
            }
        }
    }
}

pub fn assert_kernel_sites_are_loopback(kernel: &mut impl Kernel) {
    if skip_below_kernel_version((0, 23, 1), "the Metask site and gateway in auth status") {
        return;
    }
    let reply = kernel
        .call(&Call::Json(Slot::AuthStatus, String::new()))
        .expect("auth status");
    let Reply::Json(json) = reply else {
        panic!("auth status reply")
    };
    let status: Value = serde_json::from_str(&json).expect("auth status json");
    let loopback = |what: &str, value: &Value| {
        let address = value
            .as_str()
            .unwrap_or_else(|| panic!("the kernel reports no {what}: {json}"));
        assert!(
            address.starts_with(LOOPBACK_ORIGIN_PREFIX),
            "the kernel would reach {address} for the {what}; this test must stay on 127.0.0.1"
        );
    };
    loopback("Metask site", &status["metask"]["site"]);
    loopback("Metask gateway", &status["metask"]["gateway_override"]);
    let openrouter = status["providers"]
        .as_array()
        .and_then(|providers| providers.iter().find(|p| p["id"] == "openrouter"))
        .unwrap_or_else(|| panic!("the kernel lists no OpenRouter provider: {json}"));
    loopback("OpenRouter origin", &openrouter["key_grant"]["origin"]);
}
