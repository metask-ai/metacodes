#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::Slot;
use metacodes_tui::kernel::real::RealKernel;
use serde_json::Value;

const HOOK_SHELLS: &str = "the hook shell and args fields";

fn cli_kernel(
    sandbox: &kernel_support::Sandbox,
    provider: &MockProvider,
) -> (RealKernel, kernel_support::Inbox) {
    let (sink, inbox) = kernel_support::channel_sink();
    let mut cfg = kernel_support::config(sandbox, provider);
    cfg.cli_session();
    cfg.permission_mode = "bypassPermissions".into();
    let kernel = RealKernel::start(cfg, sink).expect("start");
    (kernel, inbox)
}

fn tool_names(body: &Value) -> Vec<String> {
    body["tools"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|t| t["name"].as_str().map(str::to_string))
        .collect()
}

fn run(kernel: &mut RealKernel, inbox: &mut kernel_support::Inbox, text: &str) {
    kernel.run_input(text).expect("run");
    inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
}

#[test]
fn a_cli_session_offers_the_cli_tools_and_reads_claude_md() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        std::fs::write(
            sandbox.workspace.join("CLAUDE.md"),
            "Always answer in haiku. RULE-6H1\n",
        )
        .unwrap();
        let provider = MockProvider::start(vec![Step::Text("ok".into())]);
        let (mut kernel, mut inbox) = cli_kernel(&sandbox, &provider);
        run(&mut kernel, &mut inbox, "hello");
        let bodies = provider.bodies();
        let names = tool_names(&bodies[0]);
        for wanted in [
            "Read",
            "Bash",
            "Task",
            "Agent",
            "TaskCreate",
            "TaskList",
            "WebSearch",
            "CodeMap",
            "FindSymbol",
            "NotebookEdit",
            "Monitor",
            "ToolSearch",
            "CronCreate",
        ] {
            assert!(names.iter().any(|n| n == wanted), "{wanted} in {names:?}");
        }
        let texts = kernel_support::user_texts(&bodies[0]);
        assert!(
            texts.iter().any(|t| t.contains("RULE-6H1")),
            "CLAUDE.md reaches the first request: {texts:#?}"
        );
        let policy: Value = serde_json::from_str(&kernel.policy().unwrap()).unwrap();
        for switch in [
            "project_instructions",
            "background_job_notifications",
            "session_start_date",
            "configured_mcp",
            "defer_mcp_tools",
        ] {
            assert_eq!(policy[switch], Value::Bool(true), "{switch}: {policy}");
        }
        let command = metacodes_tui::kernel::real::invoked_command(
            std::env::var_os(metacodes_tui::kernel::real::INVOKED_COMMAND_ENV),
            std::env::args_os().next().as_deref(),
        );
        assert_eq!(policy["host_command"], Value::String(command.clone()));
        assert!(
            bodies[0].to_string().contains(&command),
            "the system prompt names {command}"
        );
    });
}

#[test]
fn a_plain_session_keeps_the_conservative_defaults() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        std::fs::write(sandbox.workspace.join("CLAUDE.md"), "RULE-6H1\n").unwrap();
        let provider = MockProvider::start(vec![Step::Text("ok".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        run(&mut kernel, &mut inbox, "hello");
        let body = &provider.bodies()[0];
        assert!(!tool_names(body).iter().any(|n| n == "Task"));
        assert!(
            !kernel_support::user_texts(body)
                .iter()
                .any(|t| t.contains("RULE-6H1"))
        );
    });
}

#[test]
fn hooks_load_at_start_and_slash_hooks_reloads_changes() {
    if cfg!(windows) && kernel_support::skip_below_kernel_version((0, 23, 1), HOOK_SHELLS) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let claude = sandbox.workspace.join(".claude");
        std::fs::create_dir_all(&claude).unwrap();
        let hook = r#"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"echo blocked-by-hook >&2; exit 2"}]}]}}"#;
        std::fs::write(claude.join("settings.json"), hook).unwrap();
        let provider = MockProvider::start(vec![
            Step::Tool("Bash".into(), serde_json::json!({"command": "echo ran"})),
            Step::Text("done".into()),
            Step::Tool(
                "Bash".into(),
                serde_json::json!({"command": "echo ran-after-clear"}),
            ),
            Step::Text("done2".into()),
        ]);
        let (mut kernel, mut inbox) = cli_kernel(&sandbox, &provider);
        let Ok(Reply::Json(report)) = kernel.call(&Call::Json(Slot::ReloadHooks, "{}".into()))
        else {
            panic!("hooks report");
        };
        let report: Value = serde_json::from_str(&report).unwrap();
        assert_eq!(report["pre_tool_use"], 1, "{report}");
        run(&mut kernel, &mut inbox, "run it");
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 2);
        let last = serde_json::to_string(&bodies[1]).unwrap();
        assert!(last.contains("blocked by PreToolUse hook"), "{last}");

        std::fs::write(claude.join("settings.json"), r#"{"hooks":{}}"#).unwrap();
        let Ok(Reply::Json(removed)) = kernel.call(&Call::Json(Slot::ReloadHooks, "{}".into()))
        else {
            panic!("hooks report after removal");
        };
        let removed: Value = serde_json::from_str(&removed).unwrap();
        assert_eq!(removed["pre_tool_use"], 0, "{removed}");

        run(&mut kernel, &mut inbox, "run it again");
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 4);
        let latest = bodies[3]["messages"]
            .as_array()
            .and_then(|m| m.last())
            .expect("latest tool result")
            .to_string();
        assert!(latest.contains("ran-after-clear"), "{latest}");
        assert!(!latest.contains("blocked by PreToolUse hook"), "{latest}");

        std::fs::write(claude.join("settings.json"), hook).unwrap();
        let Ok(Reply::Json(added)) = kernel.call(&Call::Json(Slot::ReloadHooks, "{}".into()))
        else {
            panic!("hooks report after addition");
        };
        let added: Value = serde_json::from_str(&added).unwrap();
        assert_eq!(added["pre_tool_use"], 1, "{added}");
    });
}

fn hook_report_and_reply(hooks: &str) -> (Value, String) {
    let sandbox = kernel_support::sandbox();
    let claude = sandbox.workspace.join(".claude");
    std::fs::create_dir_all(&claude).unwrap();
    std::fs::write(claude.join("settings.json"), hooks).unwrap();
    let provider = MockProvider::start(vec![
        Step::Tool("Bash".into(), serde_json::json!({"command": "echo ran"})),
        Step::Text("done".into()),
    ]);
    let (mut kernel, mut inbox) = cli_kernel(&sandbox, &provider);
    let Ok(Reply::Json(report)) = kernel.call(&Call::Json(Slot::ReloadHooks, "{}".into())) else {
        panic!("hooks report");
    };
    run(&mut kernel, &mut inbox, "run it");
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 2);
    (
        serde_json::from_str(&report).unwrap(),
        serde_json::to_string(&bodies[1]).unwrap(),
    )
}

fn problem_kinds(report: &Value) -> Vec<String> {
    report["problems"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|p| p["kind"].as_str().map(str::to_string))
        .collect()
}

fn pre_tool_use_hooks(hooks: Value) -> String {
    serde_json::json!({"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": hooks}]}}).to_string()
}

#[test]
fn an_exec_form_hook_runs_its_program_with_args_and_its_exit_2_blocks() {
    if kernel_support::skip_below_kernel_version((0, 23, 1), HOOK_SHELLS) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let (program, block, allow) = if cfg!(windows) {
            ("cmd", vec!["/c", "exit 2"], vec!["/c", "exit 0"])
        } else {
            (
                "sh",
                vec!["-c", "cat >/dev/null; echo blocked-by-exec >&2; exit 2"],
                vec!["-c", "cat >/dev/null; exit 0"],
            )
        };
        let (report, last) = hook_report_and_reply(&pre_tool_use_hooks(serde_json::json!([
            {"type": "command", "command": program, "args": block}
        ])));
        assert_eq!(report["pre_tool_use"], 1, "{report}");
        assert!(problem_kinds(&report).is_empty(), "{report}");
        assert!(last.contains("blocked by PreToolUse hook"), "{last}");

        let (_, last) = hook_report_and_reply(&pre_tool_use_hooks(serde_json::json!([
            {"type": "command", "command": program, "args": allow}
        ])));
        assert!(!last.contains("blocked by PreToolUse hook"), "{last}");
    });
}

#[test]
fn a_hook_with_an_invalid_shell_is_reported_and_blocks_the_call() {
    if kernel_support::skip_below_kernel_version((0, 23, 1), HOOK_SHELLS) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let (report, last) = hook_report_and_reply(&pre_tool_use_hooks(serde_json::json!([
            {"type": "command", "command": "exit 0", "shell": "zsh", "onFailure": "block"}
        ])));
        let kinds = problem_kinds(&report);
        assert!(kinds.iter().any(|k| k == "invalid_shell"), "{report}");
        assert!(
            kinds.iter().any(|k| k == "unsupported_on_failure"),
            "{report}"
        );
        assert!(last.contains("blocked by PreToolUse hook"), "{last}");
    });
}

#[cfg(windows)]
#[test]
fn a_powershell_hook_blocks_with_exit_2_and_one_without_a_shell_field_is_reported() {
    if kernel_support::skip_below_kernel_version((0, 23, 1), HOOK_SHELLS) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let (report, last) = hook_report_and_reply(&pre_tool_use_hooks(serde_json::json!([
            {"type": "command", "command": "Write-Error x; exit 2", "shell": "powershell"}
        ])));
        assert!(problem_kinds(&report).is_empty(), "{report}");
        assert!(last.contains("blocked by PreToolUse hook"), "{last}");

        let (report, last) = hook_report_and_reply(&pre_tool_use_hooks(serde_json::json!([
            {"type": "command", "command": "Write-Error x; exit 2"}
        ])));
        assert!(
            problem_kinds(&report)
                .iter()
                .any(|k| k == "powershell_without_shell"),
            "{report}"
        );
        assert!(last.contains("blocked by PreToolUse hook"), "{last}");
    });
}

#[test]
fn a_background_command_ending_reaches_the_model_in_the_same_run() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Tool(
                "Bash".into(),
                serde_json::json!({"command": "sleep 0.3; echo BG-FINISHED", "run_in_background": true}),
            ),
            Step::Text("waiting".into()),
            Step::Text("it finished".into()),
        ]);
        let (mut kernel, mut inbox) = cli_kernel(&sandbox, &provider);
        run(&mut kernel, &mut inbox, "start it");
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 3, "{bodies:#?}");
        let last = serde_json::to_string(&bodies[2]).unwrap();
        assert!(
            last.contains("BG-FINISHED") || last.contains("background"),
            "{last}"
        );
    });
}

#[test]
fn startup_counts_config_problems_and_leaves_the_graph_to_the_first_request() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let agents = sandbox.workspace.join(".claude/agents");
        std::fs::create_dir_all(&agents).unwrap();
        std::fs::write(agents.join("nodesc.md"), "---\nname: nodesc\n---\nbody\n").unwrap();
        let provider = MockProvider::start(vec![]);
        let (kernel, _inbox) = cli_kernel(&sandbox, &provider);
        let info = kernel.session_info();
        assert_eq!(
            info.config_problems.as_deref(),
            Some("1 agent · see /agents")
        );
        assert!(
            !info.banner_alerts.iter().any(|l| l.starts_with("KG ")),
            "{:?}",
            info.banner_alerts
        );
        assert_eq!(
            info.banner_alerts.last().map(String::as_str),
            Some("config issues: 1 agent · see /agents")
        );
    });
}

#[test]
fn a_failed_resume_keeps_the_current_session() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider =
            MockProvider::start(vec![Step::Text("one".into()), Step::Text("two".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        run(&mut kernel, &mut inbox, "first");
        let before = kernel.session_id();
        let err = kernel
            .call(&Call::Resume("nonexistent-session-id-000000".into()))
            .expect_err("unknown session");
        assert!(!err.is_empty());
        assert_eq!(kernel.session_id(), before);
        run(&mut kernel, &mut inbox, "second");
        assert_eq!(provider.bodies().len(), 2);
    });
}

#[test]
fn a_new_session_that_cannot_be_set_up_keeps_the_current_one() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let extra = metacodes_tui::kernel::real_path(sandbox.dir.path())
            .unwrap()
            .join("extra");
        std::fs::create_dir_all(&extra).unwrap();
        let provider = MockProvider::start(vec![
            Step::Text("记住了".into()),
            Step::Text("还记得".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.additional_dirs = vec![extra.display().to_string()];
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        run(&mut kernel, &mut inbox, "pineapple");
        let before = kernel.session_id();
        assert!(before.is_some());

        std::fs::remove_dir(&extra).unwrap();
        let err = kernel.new_session().expect_err("the directory is gone");
        assert!(err.contains("invalid_directory"), "{err}");

        run(&mut kernel, &mut inbox, "mango");
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 2);
        let texts = kernel_support::user_texts(&bodies[1]);
        assert!(texts.iter().any(|t| t.contains("pineapple")), "{texts:#?}");
        assert!(texts.iter().any(|t| t.contains("mango")), "{texts:#?}");
        assert_eq!(kernel.session_id(), before);
    });
}

#[test]
fn add_dir_persists_across_clear() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let extra = metacodes_tui::kernel::real_path(sandbox.dir.path())
            .unwrap()
            .join("extra-dir");
        std::fs::create_dir_all(&extra).unwrap();
        let note = extra.join("note.txt");
        std::fs::write(&note, "EXTRA-DIR-PERSISTED\n").unwrap();
        let provider = MockProvider::start(vec![
            Step::Tool(
                "Read".into(),
                serde_json::json!({"file_path": note.display().to_string()}),
            ),
            Step::Text("read it".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.cli_session();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        let request =
            serde_json::json!({ "directories": [extra.display().to_string()] }).to_string();
        let Ok(Reply::Json(resp)) =
            kernel.call(&Call::Json(Slot::SetAdditionalDirectories, request))
        else {
            panic!("set additional directories");
        };
        let resp: Value = serde_json::from_str(&resp).unwrap();
        assert_eq!(
            resp["directories"],
            serde_json::json!([extra.display().to_string()])
        );

        kernel.new_session().expect("clear preserves add-dir");
        run(&mut kernel, &mut inbox, "read extra note");
        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 2);
        let last = serde_json::to_string(&bodies[1]).unwrap();
        assert!(last.contains("EXTRA-DIR-PERSISTED"), "{last}");

        std::fs::remove_file(&note).unwrap();
        std::fs::remove_dir(&extra).unwrap();
        let err = kernel.new_session().expect_err("removed dir fails clear");
        assert!(err.contains("invalid_directory"), "{err}");
    });
}

#[test]
fn the_provider_list_names_the_key_variables_logout_reports() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![]);
        let (mut kernel, _inbox) = cli_kernel(&sandbox, &provider);
        let Ok(Reply::Json(json)) = kernel.call(&Call::Json(Slot::Providers, String::new())) else {
            panic!("provider list");
        };
        let names = metacodes_tui::app::reports::key_env_names(&json, "kimi");
        assert!(names.iter().any(|n| n == "MOONSHOT_API_KEY"), "{names:?}");
    });
}

#[test]
fn reconnecting_an_unknown_mcp_server_is_an_invalid_argument() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![]);
        let (mut kernel, _inbox) = cli_kernel(&sandbox, &provider);
        let root = sandbox.workspace.display().to_string();
        let request = serde_json::json!({"workspace_root": root, "cwd": root, "server": "nope"});
        let mut last = String::new();
        for _ in 0..50 {
            match kernel.call(&Call::Json(Slot::McpConnect, request.to_string())) {
                Err(err) if err.starts_with("Busy") => {
                    std::thread::sleep(std::time::Duration::from_millis(20));
                    last = err;
                }
                Err(err) => {
                    last = err;
                    break;
                }
                Ok(reply) => panic!("{reply:?}"),
            }
        }
        assert!(last.starts_with("InvalidArgument"), "{last}");
    });
}

#[test]
fn a_refused_request_ends_the_run_with_the_provider_error() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Status(
            400,
            r#"{"type":"error","error":{"type":"invalid_request_error","message":"MOCK-BAD-REQUEST"}}"#.into(),
        )]);
        let (mut kernel, mut inbox) = cli_kernel(&sandbox, &provider);
        kernel.run_input("hello").expect("run");
        let ended = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let KernelMsg::RunEnded(end) = ended else {
            unreachable!()
        };
        assert_eq!(
            end.outcome,
            metacodes_tui::kernel::RunOutcome::Failed,
            "{end:?}"
        );
        assert_eq!(end.stop, Some(metacodes_tui::kernel::StopReason::ApiError));
        let model_error = inbox
            .seen
            .iter()
            .find_map(|m| match m {
                KernelMsg::Event(metacodes_tui::kernel::CoreEvent::ModelError(e)) => Some(e),
                _ => None,
            })
            .expect("model_error event");
        assert_eq!(model_error.category, "invalid_request");
        assert_eq!(model_error.message, "MOCK-BAD-REQUEST");
        assert_eq!(model_error.code.as_deref(), Some("invalid_request_error"));
        assert_eq!(model_error.retry_after_ms, None);
        assert_eq!(model_error.retry.as_deref(), Some("not_retryable"));
        assert_eq!(model_error.http_status, Some(400));
        assert_eq!(model_error.request_id, None);
        assert_eq!(model_error.attempts, Some(1));
        assert!(!model_error.synthetic_message);
    });
}

#[test]
fn an_unexpected_html_page_reports_synthetic_html_response_model_error_on_abi_40() {
    if kernel_support::skip_below_abi_revision(40) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        use std::io::{Read, Write};
        use std::net::TcpListener;

        let sandbox = kernel_support::sandbox();
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind html server");
        let url = format!("http://{}/v1/messages", listener.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            let Ok((mut stream, _)) = listener.accept() else {
                return;
            };
            let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(5)));
            let mut req_buf = [0u8; 4096];
            let _ = stream.read(&mut req_buf);
            let body = "<!doctype html><html><body>Sign in to Wi-Fi</body></html>";
            let resp = format!(
                "HTTP/1.1 200 OK\r\ncontent-type: text/html; charset=utf-8\r\ncontent-length: {}\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(resp.as_bytes());
            let _ = stream.flush();
            let _ = stream.read(&mut req_buf);
        });
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = metacodes_tui::kernel::real::RealConfig::new(
            sandbox.state.clone(),
            sandbox.workspace.clone(),
            url,
            "mock-model".into(),
        );
        cfg.api_key = metacodes_tui::route::Secret::new("test-key");
        cfg.cli_session();
        cfg.permission_mode = "bypassPermissions".into();
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        kernel.run_input("hello").expect("run");
        let ended = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let _ = server.join();
        let KernelMsg::RunEnded(end) = ended else {
            unreachable!()
        };
        assert_eq!(
            end.outcome,
            metacodes_tui::kernel::RunOutcome::Failed,
            "{end:?}"
        );
        assert_eq!(end.stop, Some(metacodes_tui::kernel::StopReason::ApiError));
        let model_error = inbox
            .seen
            .iter()
            .find_map(|m| match m {
                KernelMsg::Event(metacodes_tui::kernel::CoreEvent::ModelError(e)) => Some(e),
                _ => None,
            })
            .expect("model_error event");
        assert_eq!(model_error.category, "unexpected_html");
        assert_eq!(model_error.code.as_deref(), Some("html_response"));
        assert!(model_error.synthetic_message);
    });
}

#[test]
fn a_stream_cut_mid_reply_is_retried_or_reported() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Cut("half an ans".into()),
            Step::Text("the whole answer".into()),
        ]);
        let (mut kernel, mut inbox) = cli_kernel(&sandbox, &provider);
        kernel.run_input("hello").expect("run");
        let ended = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let KernelMsg::RunEnded(end) = ended else {
            unreachable!()
        };
        let requests = provider.bodies().len();
        match end.outcome {
            metacodes_tui::kernel::RunOutcome::Completed => assert_eq!(requests, 2),
            metacodes_tui::kernel::RunOutcome::Failed => {
                assert!(end.error.is_some_and(|e| !e.is_empty()))
            }
            other => panic!("{other:?}"),
        }
    });
}

#[test]
fn kernel_logs_reach_stderr_only_when_it_is_redirected() {
    use metacodes_tui::kernel::real::KernelLog;
    use metacodes_tui::kernel::real::kernel_log;
    assert_eq!(kernel_log(false, true), KernelLog::Suppressed);
    assert_eq!(kernel_log(true, true), KernelLog::Suppressed);
    assert_eq!(kernel_log(false, false), KernelLog::Stderr);
    assert_eq!(kernel_log(true, false), KernelLog::Verbose);
}

#[test]
fn the_kg_service_is_found_by_name_on_the_path_or_by_absolute_path() {
    use metacodes_tui::kernel::real::kg_service;
    let dir = tempfile::tempdir().unwrap();
    let program = dir.path().join(metacodes_tui::kernel::CLI_PROGRAM);
    std::fs::write(&program, "").unwrap();
    let path = std::env::join_paths([dir.path()]).unwrap();
    assert_eq!(
        kg_service(None, None, Some(path.clone())),
        Some(program.clone())
    );
    assert_eq!(
        kg_service(Some(program.clone().into_os_string()), None, None),
        Some(program.clone())
    );
    assert_eq!(
        kg_service(Some("bin/metacodes".into()), None, Some(path.clone())),
        None
    );
    assert_eq!(
        kg_service(Some("absent".into()), None, Some(path.clone())),
        None
    );
    assert_eq!(kg_service(None, None, None), None);
    let install = tempfile::tempdir().unwrap();
    let beside = install.path().join(metacodes_tui::kernel::CLI_PROGRAM);
    std::fs::write(&beside, "").unwrap();
    assert_eq!(
        kg_service(None, Some(install.path()), Some(path.clone())),
        Some(beside.clone())
    );
    assert_eq!(
        kg_service(
            Some(program.clone().into_os_string()),
            Some(install.path()),
            Some(path)
        ),
        Some(program)
    );
}

#[test]
fn only_the_cli_session_asks_for_progress_updates() {
    let sandbox = kernel_support::sandbox();
    let provider = MockProvider::start(vec![]);
    let mut cfg = kernel_support::config(&sandbox, &provider);
    assert!(!cfg.progress_updates);
    assert!(!cfg.full_tools);
    cfg.cli_session();
    assert!(cfg.progress_updates);
    assert!(cfg.full_tools);
}

#[test]
fn a_custom_agent_in_the_home_claude_directory_runs_as_a_subagent() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let home = metacodes_tui::kernel::real_path(sandbox.dir.path())
            .unwrap()
            .join("own-home");
        let agents = home.join(".claude/agents");
        std::fs::create_dir_all(&agents).unwrap();
        std::fs::write(
            agents.join("scout.md"),
            "---\nname: scout\ndescription: Scouts the tree\n---\nYou are the scout. SCOUT-PROMPT-7Q\n",
        )
        .unwrap();
        let provider = MockProvider::start(vec![
            Step::Tool(
                "Agent".into(),
                serde_json::json!({"subagent_type": "scout", "description": "look", "prompt": "look around"}),
            ),
            Step::Text("scouted".into()),
            Step::Text("done".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.cli_session();
        cfg.permission_mode = "bypassPermissions".into();
        cfg.workspace_home = Some(home);
        let mut kernel = RealKernel::start(cfg, sink).expect("start");
        run(&mut kernel, &mut inbox, "send the scout");
        let bodies = provider.bodies();
        assert!(
            bodies
                .iter()
                .any(|b| b["system"].to_string().contains("SCOUT-PROMPT-7Q")),
            "{bodies:#?}"
        );
    });
}

#[test]
fn the_host_command_is_the_name_the_binary_was_run_by_when_that_is_one_shell_word() {
    use metacodes_tui::kernel::real::command_name_of;
    use std::ffi::OsStr;
    assert_eq!(
        command_name_of(Some(OsStr::new("/usr/local/bin/metacodes-dev"))),
        "metacodes-dev"
    );
    assert_eq!(command_name_of(Some(OsStr::new("mc_2.1+x"))), "mc_2.1+x");
    for odd in ["-zsh", ".hidden", "my mc", "mc;rm", ""] {
        assert_eq!(
            command_name_of(Some(OsStr::new(odd))),
            "metacodes",
            "{odd:?}"
        );
    }
    assert_eq!(
        command_name_of(Some(OsStr::new(&"a".repeat(65)))),
        "metacodes"
    );
    assert_eq!(
        command_name_of(Some(OsStr::new(&"a".repeat(64)))),
        "a".repeat(64)
    );
    assert_eq!(command_name_of(None), "metacodes");
}

#[test]
fn a_name_handed_over_by_metacodes_wins_over_the_tui_binary_name() {
    use metacodes_tui::kernel::real::invoked_command;
    use std::ffi::{OsStr, OsString};
    let tui = Some(OsStr::new("/opt/mc/bin/metacodes-tui"));
    assert_eq!(
        invoked_command(Some(OsString::from("metacodes-dev")), tui),
        "metacodes-dev"
    );
    assert_eq!(invoked_command(None, tui), "metacodes-tui");
    for odd in ["", "my mc", "-x", "mc;rm"] {
        assert_eq!(
            invoked_command(Some(OsString::from(odd)), tui),
            "metacodes-tui",
            "{odd:?}"
        );
    }
}

#[test]
fn feedback_stages_the_saved_session_with_its_secrets_masked() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("noted".into())]);
        let (mut kernel, mut inbox) = cli_kernel(&sandbox, &provider);
        let early = tempfile::tempdir().unwrap();
        assert_eq!(kernel.export_session(early.path()), Ok(None));
        run(
            &mut kernel,
            &mut inbox,
            "my key is sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789",
        );
        let staged = tempfile::tempdir().unwrap();
        let exported: Value =
            serde_json::from_str(&kernel.export_session(staged.path()).unwrap().unwrap()).unwrap();
        assert_eq!(
            exported["session_id"].as_str(),
            kernel.resume_id().as_deref()
        );
        let files = exported["files"].as_array().unwrap();
        let transcript = files
            .iter()
            .find(|f| f["name"] == "transcript.jsonl")
            .unwrap();
        assert!(
            transcript["masked_lines"].as_u64().unwrap() >= 1,
            "{exported}"
        );
        let body = std::fs::read_to_string(staged.path().join("transcript.jsonl")).unwrap();
        assert!(body.contains("noted"), "{body}");
        assert!(
            !body.contains("abcdefghijklmnopqrstuvwxyz0123456789"),
            "{body}"
        );
    });
}

#[test]
fn connection_dns_url_tls_and_proxy_failures_emit_structured_codes_and_redact_secrets() {
    if kernel_support::skip_below_kernel_version(
        (0, 24, 1),
        "structured connection, URL, TLS, and proxy error codes",
    ) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        struct EnvRestore {
            vars: Vec<(&'static str, Option<std::ffi::OsString>)>,
        }
        impl EnvRestore {
            fn set(pairs: &[(&'static str, Option<&str>)]) -> Self {
                let mut vars = Vec::new();
                for (k, v) in pairs {
                    vars.push((*k, std::env::var_os(k)));
                    match v {
                        Some(val) => unsafe { std::env::set_var(k, val) },
                        None => unsafe { std::env::remove_var(k) },
                    }
                }
                Self { vars }
            }
        }
        impl Drop for EnvRestore {
            fn drop(&mut self) {
                for (k, v) in self.vars.drain(..) {
                    match v {
                        Some(val) => unsafe { std::env::set_var(k, val) },
                        None => unsafe { std::env::remove_var(k) },
                    }
                }
            }
        }

        let run_expecting_error = |base_url: String| {
            let sandbox = kernel_support::sandbox();
            let (sink, mut inbox) = kernel_support::channel_sink();
            let mut cfg = metacodes_tui::kernel::real::RealConfig::new(
                sandbox.state.clone(),
                sandbox.workspace.clone(),
                base_url,
                "mock-model".into(),
            );
            cfg.api_key = metacodes_tui::route::Secret::new("sk-test-secret-key-999");
            let mut kernel = RealKernel::start(cfg, sink).expect("start kernel");
            kernel.run_input("hello").expect("run");
            let _ = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
            let events = inbox.drain();
            events
                .iter()
                .find_map(|m| match m {
                    KernelMsg::Event(metacodes_tui::kernel::CoreEvent::ModelError(err)) => {
                        Some(err.clone())
                    }
                    _ => None,
                })
                .expect("expected ModelError event")
        };

        let _retry_guard = EnvRestore::set(&[
            ("CLAUDE_CODE_MAX_RETRIES", Some("1")),
            ("HTTPS_PROXY", None),
            ("https_proxy", None),
            ("HTTP_PROXY", None),
            ("http_proxy", None),
            ("ALL_PROXY", None),
            ("all_proxy", None),
        ]);

        let dns_err = run_expecting_error("https://nonexistent.invalid/v1/messages".into());
        assert_eq!(
            dns_err.code.as_deref(),
            Some("dns_lookup_failed"),
            "{dns_err:?}"
        );
        assert!(
            !dns_err.message.contains("UnknownHostName")
                && !dns_err.message.contains("sk-test-secret-key-999")
        );

        let closed_url = format!("{}/v1/messages", kernel_support::closed_loopback_origin());
        let port_err = run_expecting_error(closed_url);
        assert_eq!(
            port_err.code.as_deref(),
            Some(if cfg!(windows) {
                "endpoint_unreachable"
            } else {
                "connection_refused"
            }),
            "{port_err:?}"
        );
        assert!(
            !port_err.message.contains("ConnectionRefused")
                && !port_err.message.contains("sk-test-secret-key-999")
        );

        for bad_url in ["not-a-url", "ftp://127.0.0.1:8080/v1/messages"] {
            let url_err = run_expecting_error(bad_url.into());
            assert_eq!(
                url_err.category, "invalid_request",
                "{bad_url}: {url_err:?}"
            );
            assert_eq!(
                url_err.code.as_deref(),
                Some("invalid_endpoint_url"),
                "{bad_url}: {url_err:?}"
            );
            assert!(
                !url_err.message.contains("InvalidUrl")
                    && !url_err.message.contains("UnsupportedUriScheme")
                    && !url_err.message.contains("RequestFailed")
                    && !url_err.message.contains("sk-test-secret-key-999"),
                "{bad_url}: {url_err:?}"
            );
        }

        #[cfg(not(windows))]
        {
            use std::io::BufRead;
            use std::process::{Command, Stdio};
            let cert_dir = tempfile::tempdir().expect("cert tempdir");
            let script = concat!(
                "import ssl, socket, subprocess, sys\n",
                "d = sys.argv[1]\n",
                "subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', f'{d}/srv.key', '-out', f'{d}/srv.pem', '-days', '1', '-subj', '/CN=wrong.invalid'], check=True, stderr=subprocess.DEVNULL)\n",
                "ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)\n",
                "ctx.load_cert_chain(f'{d}/srv.pem', f'{d}/srv.key')\n",
                "ls = socket.socket()\n",
                "ls.bind(('127.0.0.1', 0))\n",
                "ls.listen(8)\n",
                "sys.stdout.write(str(ls.getsockname()[1]) + '\\n')\n",
                "sys.stdout.flush()\n",
                "while True:\n",
                "    try:\n",
                "        c, _ = ls.accept()\n",
                "    except OSError:\n",
                "        break\n",
                "    try:\n",
                "        s = ctx.wrap_socket(c, server_side=True)\n",
                "        s.recv(1024)\n",
                "        s.close()\n",
                "    except Exception:\n",
                "        c.close()\n",
            );
            let mut child = Command::new("/usr/bin/python3")
                .args(["-c", script, &cert_dir.path().display().to_string()])
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
                .expect("spawn python tls server");
            let mut line = String::new();
            std::io::BufReader::new(child.stdout.take().unwrap())
                .read_line(&mut line)
                .expect("read tls port");
            let port: u16 = line.trim().parse().expect("parse tls port");
            let tls_err = run_expecting_error(format!("https://127.0.0.1:{port}/v1/messages"));
            let _ = child.kill();
            let _ = child.wait();
            assert_eq!(
                tls_err.code.as_deref(),
                Some("tls_handshake_failed"),
                "{tls_err:?}"
            );
            assert!(
                !tls_err.message.contains("TlsInitializationFailed")
                    && !tls_err.message.contains("sk-test-secret-key-999")
            );
            assert!(
                tls_err.message.find("network").expect("network")
                    < tls_err.message.find("certificate").expect("certificate"),
                "{tls_err:?}"
            );
        }

        {
            use std::io::Read;
            use std::net::TcpListener;
            let listener = TcpListener::bind("127.0.0.1:0").expect("bind tls drop");
            let drop_port = listener.local_addr().unwrap().port();
            let handle = std::thread::spawn(move || {
                if let Ok((mut sock, _)) = listener.accept() {
                    let mut buf = [0u8; 512];
                    let _ = sock.read(&mut buf);
                }
            });
            let drop_err =
                run_expecting_error(format!("https://127.0.0.1:{drop_port}/v1/messages"));
            let _ = handle.join();
            assert_eq!(
                drop_err.code.as_deref(),
                Some("tls_handshake_dropped"),
                "{drop_err:?}"
            );
            assert!(
                drop_err
                    .message
                    .contains("encrypted connection disconnected"),
                "{drop_err:?}"
            );
            assert!(
                !drop_err.message.contains("expired") && !drop_err.message.contains("system clock"),
                "{drop_err:?}"
            );
        }

        {
            use std::io::Read;
            use std::net::TcpListener;
            let listener = TcpListener::bind("127.0.0.1:0").expect("bind http drop");
            let http_port = listener.local_addr().unwrap().port();
            let handle = std::thread::spawn(move || {
                if let Ok((mut sock, _)) = listener.accept() {
                    let mut buf = [0u8; 2048];
                    let _ = sock.read(&mut buf);
                }
            });
            let http_drop_err =
                run_expecting_error(format!("http://127.0.0.1:{http_port}/v1/messages"));
            let _ = handle.join();
            assert_eq!(
                http_drop_err.code.as_deref(),
                Some("connection_interrupted"),
                "{http_drop_err:?}"
            );
            assert!(
                http_drop_err
                    .message
                    .contains("interrupted after connecting"),
                "{http_drop_err:?}"
            );
            assert!(
                !http_drop_err.message.contains("Could not connect"),
                "{http_drop_err:?}"
            );
        }

        let dead_proxy = kernel_support::closed_loopback_origin();
        let proxy_port = dead_proxy.rsplit(':').next().unwrap().to_string();
        let proxy_val = format!("http://proxyuser:secretpass@127.0.0.1:{proxy_port}");
        {
            let _proxy_guard = EnvRestore::set(&[("HTTPS_PROXY", Some(&proxy_val))]);
            let proxy_err = run_expecting_error("https://example.invalid/v1/messages".into());
            assert_eq!(
                proxy_err.code.as_deref(),
                Some("proxy_unreachable"),
                "{proxy_err:?}"
            );
            assert!(proxy_err.message.contains("HTTPS_PROXY"), "{proxy_err:?}");
            for secret in [
                "sk-test-secret-key-999",
                "proxyuser",
                "secretpass",
                &proxy_port,
            ] {
                assert!(
                    !proxy_err.message.contains(secret),
                    "leaked {secret} in {proxy_err:?}"
                );
            }
        }
    });
}
