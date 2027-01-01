#![cfg(feature = "kernel")]

mod kernel_support;

use std::io::ErrorKind;
use std::io::Read;
use std::io::Write;
use std::net::TcpListener;
use std::net::TcpStream;
use std::process::Command;
use std::process::Output;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicUsize;
use std::sync::atomic::Ordering;
use std::thread;
use std::time::Duration;
use std::time::Instant;

use kernel_support::MockProvider;
use kernel_support::Step;
use serde_json::Value;

struct OtlpRequest {
    request_line: String,
    content_type: String,
    authorization: String,
    body: String,
}

struct FakeCollector {
    addr: std::net::SocketAddr,
    stop: Arc<AtomicBool>,
    connections: Arc<AtomicUsize>,
    requests: Arc<Mutex<Vec<OtlpRequest>>>,
    handle: Option<thread::JoinHandle<()>>,
}

impl FakeCollector {
    fn start(silent: bool) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake collector");
        let addr = listener.local_addr().expect("collector addr");
        let stop = Arc::new(AtomicBool::new(false));
        let connections = Arc::new(AtomicUsize::new(0));
        let requests = Arc::new(Mutex::new(Vec::new()));
        let stop_bg = Arc::clone(&stop);
        let conn_bg = Arc::clone(&connections);
        let req_bg = Arc::clone(&requests);
        let handle = thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(mut stream) = stream else {
                    break;
                };
                if stop_bg.load(Ordering::Acquire) {
                    break;
                }
                conn_bg.fetch_add(1, Ordering::AcqRel);
                if silent {
                    let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
                    let mut sink = [0u8; 4096];
                    while !stop_bg.load(Ordering::Acquire) {
                        match stream.read(&mut sink) {
                            Ok(0) => break,
                            Ok(_) => {}
                            Err(err)
                                if matches!(
                                    err.kind(),
                                    ErrorKind::WouldBlock | ErrorKind::TimedOut
                                ) =>
                            {
                                thread::sleep(Duration::from_millis(20));
                            }
                            Err(_) => break,
                        }
                    }
                    continue;
                }
                if let Some(req) = read_http_request(&mut stream) {
                    req_bg.lock().expect("lock requests").push(req);
                    let _ = stream.write_all(
                        b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
                    );
                    let _ = stream.flush();
                }
            }
        });
        Self {
            addr,
            stop,
            connections,
            requests,
            handle: Some(handle),
        }
    }

    fn base_url(&self) -> String {
        format!("http://{}", self.addr)
    }

    fn connections(&self) -> usize {
        self.connections.load(Ordering::Acquire)
    }

    fn requests(&self) -> Vec<OtlpRequest> {
        self.requests
            .lock()
            .expect("lock requests")
            .iter()
            .map(|r| OtlpRequest {
                request_line: r.request_line.clone(),
                content_type: r.content_type.clone(),
                authorization: r.authorization.clone(),
                body: r.body.clone(),
            })
            .collect()
    }
}

impl Drop for FakeCollector {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        let _ = TcpStream::connect(self.addr);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

fn read_http_request(stream: &mut TcpStream) -> Option<OtlpRequest> {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let mut buf = Vec::new();
    let mut chunk = [0u8; 4096];
    let head_end = loop {
        let n = stream.read(&mut chunk).ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&chunk[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos;
        }
    };
    let head = String::from_utf8_lossy(&buf[..head_end]).into_owned();
    let mut lines = head.lines();
    let request_line = lines.next()?.to_string();
    let mut content_length: usize = 0;
    let mut content_type = String::new();
    let mut authorization = String::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim();
            let val = v.trim();
            if key.eq_ignore_ascii_case("content-length") {
                content_length = val.parse().unwrap_or(0);
            } else if key.eq_ignore_ascii_case("content-type") {
                content_type = val.to_string();
            } else if key.eq_ignore_ascii_case("authorization") {
                authorization = val.to_string();
            }
        }
    }
    let body_start = head_end + 4;
    while buf.len() < body_start + content_length {
        let n = stream.read(&mut chunk).ok()?;
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&chunk[..n]);
    }
    let body_end = (body_start + content_length).min(buf.len());
    let body = String::from_utf8_lossy(&buf[body_start..body_end]).into_owned();
    Some(OtlpRequest {
        request_line,
        content_type,
        authorization,
        body,
    })
}

fn windows_env() -> Vec<(String, String)> {
    ["SystemRoot", "windir", "TEMP", "TMP", "ComSpec", "PATHEXT"]
        .into_iter()
        .filter(|_| cfg!(windows))
        .filter_map(|name| Some((name.to_string(), std::env::var(name).ok()?)))
        .collect()
}

fn run_tui_turn(provider: &MockProvider, extra_env: &[(&str, &str)], prompt: &str) -> Output {
    let state = tempfile::tempdir().expect("state");
    let home = tempfile::tempdir().expect("home");
    let work = tempfile::tempdir().expect("work");
    let bin = std::env::var_os("CARGO_BIN_EXE_metacodes-tui")
        .expect("cargo sets CARGO_BIN_EXE_metacodes-tui");
    let mut cmd = Command::new(bin);
    cmd.args([
        "--provider",
        "anthropic",
        "--base-url",
        &provider.url,
        "--model",
        "mock-model",
        "--api-key",
        "test-key",
        "--state-dir",
        &state.path().display().to_string(),
        "--permission",
        "bypassPermissions",
    ])
    .env_clear()
    .env("HOME", home.path())
    .env("TERM", "dumb")
    .envs(kernel_support::bundle_tools_env())
    .envs(windows_env())
    .envs(extra_env.iter().copied())
    .current_dir(work.path())
    .stdin(Stdio::piped())
    .stdout(Stdio::piped())
    .stderr(Stdio::piped());
    let mut child = cmd.spawn().expect("spawn metacodes-tui");
    let mut stdin = child.stdin.take().expect("stdin");
    stdin
        .write_all(format!("{prompt}\n").as_bytes())
        .expect("write prompt");
    drop(stdin);
    child.wait_with_output().expect("wait metacodes-tui")
}

#[test]
fn otlp_endpoint_exports_traces_from_interactive_tui() {
    let collector = FakeCollector::start(false);
    let provider = MockProvider::start(vec![Step::Text("telemetry reply".into())]);
    let endpoint = collector.base_url();
    let out = run_tui_turn(
        &provider,
        &[
            ("OTEL_EXPORTER_OTLP_ENDPOINT", &endpoint),
            ("OTEL_EXPORTER_OTLP_PROTOCOL", "http/json"),
            (
                "OTEL_EXPORTER_OTLP_HEADERS",
                "authorization=Bearer%20tui-token",
            ),
            ("OTEL_SERVICE_NAME", "tui-otlp-test"),
            ("METACODES_LOG", "otel:debug"),
        ],
        "secret prompt words",
    );
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "stdout={stdout}\nstderr={stderr}");
    assert!(
        stdout.contains("telemetry reply"),
        "stdout={stdout}\nstderr={stderr}"
    );
    assert!(
        stderr.contains("exporting traces to"),
        "expected otel exporter startup log in stderr: {stderr}"
    );

    let requests = collector.requests();
    assert!(
        !requests.is_empty(),
        "expected OTLP trace export request to fake collector, got 0 (stderr={stderr})"
    );
    let req = &requests[0];
    assert!(
        req.request_line.starts_with("POST /v1/traces HTTP/"),
        "unexpected request line: {}",
        req.request_line
    );
    assert_eq!(req.content_type, "application/json");
    assert_eq!(req.authorization, "Bearer tui-token");

    let parsed: Value = serde_json::from_str(&req.body).expect("valid OTLP JSON");
    let rs = parsed["resourceSpans"]
        .as_array()
        .expect("resourceSpans array");
    assert!(!rs.is_empty(), "empty resourceSpans: {}", req.body);
    let service_name = rs[0]["resource"]["attributes"]
        .as_array()
        .expect("resource attributes")
        .iter()
        .find(|a| a["key"] == "service.name")
        .and_then(|a| a["value"]["stringValue"].as_str());
    assert_eq!(service_name, Some("tui-otlp-test"));
    let spans = rs[0]["scopeSpans"][0]["spans"]
        .as_array()
        .expect("spans array");
    assert!(
        spans.iter().any(|s| s["name"] == "invoke_agent metacodes"),
        "missing root invoke_agent span: {}",
        req.body
    );
    assert!(
        !req.body.contains("secret prompt words"),
        "message content exported without opt-in: {}",
        req.body
    );
}

#[test]
fn otlp_traces_endpoint_variable_exports_as_is() {
    let collector = FakeCollector::start(false);
    let provider = MockProvider::start(vec![Step::Text("custom path reply".into())]);
    let endpoint = format!("{}/custom/traces", collector.base_url());
    let out = run_tui_turn(
        &provider,
        &[
            ("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", &endpoint),
            ("OTEL_EXPORTER_OTLP_TRACES_PROTOCOL", "http/json"),
        ],
        "trace custom path",
    );
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "stdout={stdout}\nstderr={stderr}");
    assert!(
        stdout.contains("custom path reply"),
        "stdout={stdout}\nstderr={stderr}"
    );

    let requests = collector.requests();
    assert!(
        !requests.is_empty(),
        "expected OTLP trace export request to custom endpoint, got 0 (stderr={stderr})"
    );
    assert!(
        requests[0]
            .request_line
            .starts_with("POST /custom/traces HTTP/"),
        "unexpected request line: {}",
        requests[0].request_line
    );
    assert!(
        requests[0].body.contains("invoke_agent metacodes"),
        "missing root span: {}",
        requests[0].body
    );
}

#[test]
fn no_otlp_endpoint_sends_no_requests_and_starts_no_exporter() {
    let provider_unconfigured = MockProvider::start(vec![Step::Text("quiet reply".into())]);
    let out_unconfigured = run_tui_turn(
        &provider_unconfigured,
        &[("METACODES_LOG", "otel:debug")],
        "no endpoint configured",
    );
    let stdout = String::from_utf8_lossy(&out_unconfigured.stdout);
    let stderr = String::from_utf8_lossy(&out_unconfigured.stderr);
    assert!(
        out_unconfigured.status.success(),
        "stdout={stdout}\nstderr={stderr}"
    );
    assert!(
        stdout.contains("quiet reply"),
        "stdout={stdout}\nstderr={stderr}"
    );
    assert!(
        !stderr.contains("exporting traces to"),
        "exporter started without OTEL endpoint: {stderr}"
    );

    let collector = FakeCollector::start(false);
    let provider_disabled = MockProvider::start(vec![Step::Text("disabled reply".into())]);
    let endpoint = collector.base_url();
    let out_disabled = run_tui_turn(
        &provider_disabled,
        &[
            ("OTEL_EXPORTER_OTLP_ENDPOINT", &endpoint),
            ("OTEL_TRACES_EXPORTER", "none"),
            ("METACODES_LOG", "otel:debug"),
        ],
        "exporter none",
    );
    let stdout_disabled = String::from_utf8_lossy(&out_disabled.stdout);
    let stderr_disabled = String::from_utf8_lossy(&out_disabled.stderr);
    assert!(
        out_disabled.status.success(),
        "stdout={stdout_disabled}\nstderr={stderr_disabled}"
    );
    assert_eq!(
        collector.connections(),
        0,
        "collector received unexpected connection when OTEL_TRACES_EXPORTER=none"
    );
    assert!(
        !stderr_disabled.contains("exporting traces to"),
        "exporter started when OTEL_TRACES_EXPORTER=none: {stderr_disabled}"
    );
}

#[test]
fn unreachable_otlp_endpoint_does_not_hang_exit() {
    let unused_listener = TcpListener::bind("127.0.0.1:0").expect("bind unused port");
    let closed_addr = unused_listener.local_addr().expect("unused addr");
    drop(unused_listener);
    let closed_endpoint = format!("http://{closed_addr}");

    let provider_closed = MockProvider::start(vec![Step::Text("closed port reply".into())]);
    let start_closed = Instant::now();
    let out_closed = run_tui_turn(
        &provider_closed,
        &[
            ("OTEL_EXPORTER_OTLP_ENDPOINT", &closed_endpoint),
            ("OTEL_EXPORTER_OTLP_TIMEOUT", "20000"),
        ],
        "closed port",
    );
    let elapsed_closed = start_closed.elapsed();
    let stdout_closed = String::from_utf8_lossy(&out_closed.stdout);
    let stderr_closed = String::from_utf8_lossy(&out_closed.stderr);
    assert!(
        out_closed.status.success(),
        "stdout={stdout_closed}\nstderr={stderr_closed}"
    );
    assert!(
        elapsed_closed < Duration::from_secs(12),
        "exit with closed collector port took {elapsed_closed:?}"
    );

    let black_hole = FakeCollector::start(true);
    let hole_endpoint = black_hole.base_url();
    let provider_hole = MockProvider::start(vec![Step::Text("black hole reply".into())]);
    let start_hole = Instant::now();
    let out_hole = run_tui_turn(
        &provider_hole,
        &[
            ("OTEL_EXPORTER_OTLP_ENDPOINT", &hole_endpoint),
            ("OTEL_EXPORTER_OTLP_TIMEOUT", "20000"),
        ],
        "black hole",
    );
    let elapsed_hole = start_hole.elapsed();
    let stdout_hole = String::from_utf8_lossy(&out_hole.stdout);
    let stderr_hole = String::from_utf8_lossy(&out_hole.stderr);
    assert!(
        out_hole.status.success(),
        "stdout={stdout_hole}\nstderr={stderr_hole}"
    );
    assert!(
        elapsed_hole < Duration::from_secs(12),
        "exit with black-holed collector took {elapsed_hole:?}"
    );
}
