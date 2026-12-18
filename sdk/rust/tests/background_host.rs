use std::io::{BufRead, BufReader, Read, Write};
use std::mem::size_of;
use std::net::{TcpListener, TcpStream};
use std::os::raw::c_void;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use metask_agentcore_sys::raw;
use metask_agentcore_sys::{borrowed_bytes, bytes_view, host_bytes_from_vec, release_host_bytes, Api};

const TASK_INPUT: &str = "{\\\"description\\\":\\\"echo\\\",\\\"prompt\\\":\\\"Echo one\\\",\\\"run_in_background\\\":true}";
const HOST_INPUT: &str = "{\\\"text\\\":\\\"hello\\\"}";

fn tool_use(id: &str, name: &str, input: &str) -> String {
    format!(
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n\
         data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{id}\",\"name\":\"{name}\",\"input\":{{}}}}}}\n\n\
         data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{input}\"}}}}\n\n\
         data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n\
         data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\",\"stop_sequence\":null}},\"usage\":{{\"output_tokens\":1}}}}\n\n\
         data: {{\"type\":\"message_stop\"}}\n\n",
        id = id,
        name = name,
        input = input
    )
}

fn final_text(text: &str) -> String {
    format!(
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n\
         data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}\n\n\
         data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"text_delta\",\"text\":\"{text}\"}}}}\n\n\
         data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n\
         data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"end_turn\",\"stop_sequence\":null}},\"usage\":{{\"output_tokens\":1}}}}\n\n\
         data: {{\"type\":\"message_stop\"}}\n\n",
        text = text
    )
}

struct Loopback {
    url: String,
    requests: Arc<Mutex<Vec<String>>>,
}

fn serve_script(script: Vec<String>) -> Loopback {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
    let url = format!("http://{}", listener.local_addr().unwrap());
    let requests = Arc::new(Mutex::new(Vec::new()));
    let seen = Arc::clone(&requests);
    thread::spawn(move || {
        for body in script {
            let (stream, _) = match listener.accept() {
                Ok(connection) => connection,
                Err(_) => return,
            };
            let request = read_request(&stream);
            seen.lock().unwrap().push(request);
            let mut stream = stream;
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";
            let _ = stream.write_all(head.as_bytes());
            let _ = stream.write_all(body.as_bytes());
            let _ = stream.flush();
        }
    });
    Loopback { url, requests }
}

fn read_request(stream: &TcpStream) -> String {
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    let mut length = 0usize;
    loop {
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        if line == "\r\n" || line.is_empty() {
            break;
        }
        if let Some(value) = line.to_ascii_lowercase().strip_prefix("content-length:") {
            length = value.trim().parse().unwrap();
        }
    }
    let mut body = vec![0u8; length];
    reader.read_exact(&mut body).unwrap();
    String::from_utf8(body).unwrap()
}

struct Probe {
    run_returned: AtomicBool,
    run_returned_at_callback: AtomicBool,
    host_calls: AtomicU32,
    ui_calls: AtomicU32,
    run_id: AtomicU64,
    job_id: Mutex<Option<String>>,
}

extern "C" fn host_echo(
    ctx: *mut c_void,
    run: *const raw::metask_agentcore_run_context_v1,
    args: raw::metask_agentcore_bytes_view_v1,
    out: *mut raw::metask_agentcore_owned_bytes_v1,
) -> u32 {
    let probe = unsafe { &*(ctx as *const Probe) };
    let run = unsafe { &*run };
    let args = unsafe { borrowed_bytes(args) }.unwrap();
    if !std::str::from_utf8(args).unwrap().contains("hello") {
        return raw::METASK_AGENTCORE_HOST_FAILED;
    }
    let started = Instant::now();
    while !probe.run_returned.load(Ordering::Acquire) && started.elapsed() < Duration::from_secs(5) {
        thread::sleep(Duration::from_millis(1));
    }
    probe
        .run_returned_at_callback
        .store(probe.run_returned.load(Ordering::Acquire), Ordering::Release);
    probe.run_id.store(run.run_id, Ordering::Release);
    *probe.job_id.lock().unwrap() = run.job_id().unwrap().map(str::to_owned);
    probe.host_calls.fetch_add(1, Ordering::AcqRel);
    unsafe { *out = host_bytes_from_vec(b"host-ok".to_vec()) };
    raw::METASK_AGENTCORE_HOST_OK
}

unsafe extern "C" fn host_release(_ctx: *mut c_void, out: *mut raw::metask_agentcore_owned_bytes_v1) {
    let _ = unsafe { release_host_bytes(out) };
}

extern "C" fn on_event(
    _ctx: *mut c_void,
    _run: *const raw::metask_agentcore_run_context_v1,
    _event: raw::metask_agentcore_bytes_view_v1,
) -> u32 {
    raw::METASK_AGENTCORE_EVENT_CONTINUE
}

extern "C" fn on_ui_request(
    ctx: *mut c_void,
    _run: *const raw::metask_agentcore_run_context_v1,
    _request: raw::metask_agentcore_bytes_view_v1,
    _out: *mut raw::metask_agentcore_owned_bytes_v1,
) -> u32 {
    let probe = unsafe { &*(ctx as *const Probe) };
    probe.ui_calls.fetch_add(1, Ordering::AcqRel);
    raw::METASK_AGENTCORE_UI_FATAL
}

unsafe extern "C" fn release_response(_ctx: *mut c_void, _out: *mut raw::metask_agentcore_owned_bytes_v1) {}

fn release_buffer(api: &raw::metask_agentcore_api_v1, owned: *mut raw::metask_agentcore_owned_bytes_v1) {
    unsafe { (api.buffer_release.unwrap())(owned) };
}

fn take(api: &raw::metask_agentcore_api_v1, owned: &mut raw::metask_agentcore_owned_bytes_v1) -> String {
    let text = String::from_utf8(unsafe { borrowed_bytes(bytes_view_of(owned)) }.unwrap().to_vec()).unwrap();
    release_buffer(api, owned);
    text
}

fn bytes_view_of(owned: &raw::metask_agentcore_owned_bytes_v1) -> raw::metask_agentcore_bytes_view_v1 {
    raw::metask_agentcore_bytes_view_v1 {
        ptr: owned.ptr as *const u8,
        len: owned.len,
    }
}

fn job_list(api: &raw::metask_agentcore_api_v1, session: *mut raw::metask_agentcore_session) -> String {
    let list = unsafe { (*api.jobs).list }.unwrap();
    let request = b"{}";
    let mut out = raw::metask_agentcore_owned_bytes_v1 { ptr: ptr::null_mut(), len: 0 };
    let mut diagnostic = raw::metask_agentcore_owned_bytes_v1 { ptr: ptr::null_mut(), len: 0 };
    let status = unsafe {
        list(
            session,
            bytes_view(request),
            &mut out,
            &mut diagnostic,
        )
    };
    assert_eq!(status, raw::METASK_AGENTCORE_STATUS_OK);
    release_buffer(api, &mut diagnostic);
    take(api, &mut out)
}

fn agent_job(listing: &str) -> Option<(String, String)> {
    let start = listing.find("\"id\":\"agent_")? + "\"id\":\"".len();
    let id = listing[start..].split('"').next()?.to_owned();
    let status = listing[start..].split("\"status\":\"").nth(1)?.split('"').next()?.to_owned();
    Some((id, status))
}

#[test]
fn background_task_sub_agent_calls_a_host_tool_after_its_run_returned() {
    let api = Api::discover().expect("AgentCore exact discovery");
    let raw_api = unsafe { &*api.as_raw() };
    let loopback = serve_script(vec![
        tool_use("t1", "Task", TASK_INPUT),
        tool_use("host", "HostEcho", HOST_INPUT),
        final_text("done"),
    ]);
    let root = std::env::temp_dir().join(format!("metask-agentcore-bg-{}", std::process::id()));
    std::fs::create_dir_all(&root).unwrap();

    let probe = Probe {
        run_returned: AtomicBool::new(false),
        run_returned_at_callback: AtomicBool::new(false),
        host_calls: AtomicU32::new(0),
        ui_calls: AtomicU32::new(0),
        run_id: AtomicU64::new(0),
        job_id: Mutex::new(None),
    };
    let mut host_tool: raw::metask_agentcore_host_tool_v1 = unsafe { std::mem::zeroed() };
    host_tool.struct_size = size_of::<raw::metask_agentcore_host_tool_v1>() as u32;
    host_tool.ctx = &probe as *const Probe as *mut c_void;
    host_tool.name = bytes_view(b"HostEcho");
    host_tool.description = bytes_view(b"Echo a value through the Host");
    let schema = b"{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}";
    host_tool.input_schema_json = bytes_view(schema);
    host_tool.execute = Some(host_echo);
    host_tool.release_result = Some(host_release);
    let host_tools = [host_tool];
    let task = bytes_view(b"Task");
    let builtin = [task];

    let mut runtime_config: raw::metask_agentcore_runtime_config_v1 = unsafe { std::mem::zeroed() };
    runtime_config.struct_size = size_of::<raw::metask_agentcore_runtime_config_v1>() as u32;
    runtime_config.builtin_tools = builtin.as_ptr();
    runtime_config.builtin_tool_count = builtin.len() as u64;
    runtime_config.host_tools = host_tools.as_ptr();
    runtime_config.host_tool_count = host_tools.len() as u64;
    let mut runtime: *mut raw::metask_agentcore_runtime = ptr::null_mut();
    let mut diagnostic = raw::metask_agentcore_owned_bytes_v1 { ptr: ptr::null_mut(), len: 0 };
    let create = unsafe { (*raw_api.runtime).create }.unwrap();
    assert_eq!(
        unsafe { create(&runtime_config, ptr::null(), &mut runtime, &mut diagnostic) },
        raw::METASK_AGENTCORE_STATUS_OK
    );
    release_buffer(raw_api, &mut diagnostic);

    let allowed = [bytes_view(b"Task"), bytes_view(b"HostEcho")];
    let mut host: raw::metask_agentcore_session_host_config_v1 = unsafe { std::mem::zeroed() };
    host.struct_size = size_of::<raw::metask_agentcore_session_host_config_v1>() as u32;
    host.provider_kind_code = raw::METASK_AGENTCORE_PROVIDER_ANTHROPIC;
    host.permission_mode_code = raw::METASK_AGENTCORE_PERMISSION_AUTO;
    host.shell_policy_code = raw::METASK_AGENTCORE_SHELL_DISABLED;
    host.api_key = bytes_view(b"test-key");
    host.base_url = bytes_view(loopback.url.as_bytes());
    host.workspace_root = bytes_view(root.to_str().unwrap().as_bytes());
    host.workspace_home = bytes_view(root.to_str().unwrap().as_bytes());
    host.allowed_tools = allowed.as_ptr();
    host.allowed_tool_count = allowed.len() as u64;
    let mut create_config: raw::metask_agentcore_session_create_config_v1 = unsafe { std::mem::zeroed() };
    create_config.struct_size = size_of::<raw::metask_agentcore_session_create_config_v1>() as u32;
    create_config.host = &host;
    create_config.model = bytes_view(b"test-model");
    let mut callbacks: raw::metask_agentcore_session_callbacks_v1 = raw::metask_agentcore_session_callbacks_v1::empty();
    callbacks.ctx = &probe as *const Probe as *mut c_void;
    callbacks.on_event = Some(on_event);
    callbacks.on_ui_request = Some(on_ui_request);
    callbacks.release_response = Some(release_response);
    callbacks.flags = raw::METASK_AGENTCORE_CALLBACK_FLAG_BACKGROUND_HOST_TOOLS;
    let mut session: *mut raw::metask_agentcore_session = ptr::null_mut();
    let session_create = unsafe { (*raw_api.session).create }.unwrap();
    assert_eq!(
        unsafe { session_create(runtime, &create_config, &callbacks, &mut session, &mut diagnostic) },
        raw::METASK_AGENTCORE_STATUS_OK
    );
    release_buffer(raw_api, &mut diagnostic);

    let prompt = b"PARENT delegate";
    let mut run_input: raw::metask_agentcore_run_input_v1 = unsafe { std::mem::zeroed() };
    run_input.struct_size = size_of::<raw::metask_agentcore_run_input_v1>() as u32;
    run_input.kind_code = raw::METASK_AGENTCORE_RUN_INPUT_TEXT;
    run_input.text = bytes_view(prompt);
    let mut options: raw::metask_agentcore_run_options_v1 = unsafe { std::mem::zeroed() };
    options.struct_size = size_of::<raw::metask_agentcore_run_options_v1>() as u32;
    options.max_turns = 1;
    let mut result: raw::metask_agentcore_run_result_v1 = unsafe { std::mem::zeroed() };
    result.struct_size = size_of::<raw::metask_agentcore_run_result_v1>() as u32;
    let run = unsafe { (*raw_api.session).run_input }.unwrap();
    assert_eq!(
        unsafe { run(session, 1, &run_input, &options, &mut result, &mut diagnostic) },
        raw::METASK_AGENTCORE_STATUS_OK
    );
    release_buffer(raw_api, &mut diagnostic);
    probe.run_returned.store(true, Ordering::Release);

    let started = Instant::now();
    let (job, status) = loop {
        let listing = job_list(raw_api, session);
        if let Some((id, status)) = agent_job(&listing) {
            if status != "running" {
                break (id, status);
            }
        }
        assert!(started.elapsed() < Duration::from_secs(10), "the background sub-agent did not finish");
        thread::sleep(Duration::from_millis(10));
    };

    assert_eq!(probe.host_calls.load(Ordering::Acquire), 1);
    assert_eq!(probe.ui_calls.load(Ordering::Acquire), 0);
    assert!(probe.run_returned_at_callback.load(Ordering::Acquire));
    assert_eq!(probe.run_id.load(Ordering::Acquire), 1);
    assert_eq!(probe.job_id.lock().unwrap().as_deref(), Some(job.as_str()));
    assert_eq!(status, "done");
    let requests = loopback.requests.lock().unwrap();
    assert_eq!(requests.len(), 3);
    assert!(requests[2].contains("host-ok"));

    let destroy = unsafe { (*raw_api.session).destroy }.unwrap();
    assert_eq!(unsafe { destroy(session, &mut diagnostic) }, raw::METASK_AGENTCORE_STATUS_OK);
    release_buffer(raw_api, &mut diagnostic);
    let destroy_runtime = unsafe { (*raw_api.runtime).destroy }.unwrap();
    assert_eq!(unsafe { destroy_runtime(runtime, &mut diagnostic) }, raw::METASK_AGENTCORE_STATUS_OK);
    release_buffer(raw_api, &mut diagnostic);
    let _ = std::fs::remove_dir_all(&root);
}
