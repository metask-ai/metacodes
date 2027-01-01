#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::app::settings;
use metacodes_tui::app::settings::PermissionPlaces;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::PermissionRules;
use metacodes_tui::kernel::UiRequest;
use metacodes_tui::kernel::UiResponse;
use metacodes_tui::kernel::event::PermissionChoice;
use metacodes_tui::kernel::real::RealKernel;
use serde_json::json;

fn write_step(path: &std::path::Path, content: &str) -> Step {
    Step::Tool(
        "Write".into(),
        json!({"file_path": path.display().to_string(), "content": content}),
    )
}

#[test]
fn always_allow_saved_by_the_ui_comes_back_through_update_permission_rules() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let first = sandbox.workspace.join("first.txt");
        let second = sandbox.workspace.join("second.txt");
        std::fs::create_dir_all(sandbox.workspace.join(".git")).unwrap();
        let home = tempfile::tempdir().unwrap();
        let places = PermissionPlaces::discover(&sandbox.workspace, Some(home.path().into()));
        assert!(places.always_comes_back());
        let provider = MockProvider::start(vec![
            write_step(&first, "one\n"),
            Step::Text("done".into()),
            write_step(&second, "two\n"),
            Step::Text("done again".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("write first").expect("run");
        let KernelMsg::UiRequest(UiRequest::Permission(request)) =
            inbox.wait_for(|m| matches!(m, KernelMsg::UiRequest(_) | KernelMsg::RunEnded(_)))
        else {
            panic!("expected a permission request, saw {:#?}", inbox.seen);
        };
        assert!(request.responses.contains(&PermissionChoice::AllowSession));
        assert!(request.responses.contains(&PermissionChoice::AllowTool));
        assert!(request.responses.contains(&PermissionChoice::DenyTool));
        kernel.answer(UiResponse::Permission {
            choice: PermissionChoice::AllowSession,
            request_id: request.request_id.clone(),
            policy_generation: request.policy_generation,
            rule_id: request.candidate.as_ref().map(|c| c.rule_id.clone()),
        });
        settings::add_allow_rule(&places, &request.tool.name).expect("persist");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        assert!(first.exists());
        let session = PermissionRules {
            allow: vec!["Write".into()],
            ..PermissionRules::default()
        };
        let rules = settings::merged(&places, &session);
        assert_eq!(rules.allow, vec!["Write".to_string()]);
        kernel.update_permission_rules(&rules).expect("import");
        inbox.seen.clear();
        kernel.run_input("write second").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::UiRequest(_) | KernelMsg::RunEnded(_)));
        assert!(
            !inbox
                .seen
                .iter()
                .any(|m| matches!(m, KernelMsg::UiRequest(_))),
            "{:#?}",
            inbox.seen
        );
        assert_eq!(std::fs::read_to_string(&second).unwrap(), "two\n");
    });
}

#[test]
fn rules_loaded_at_start_reach_the_session() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let allowed = sandbox.workspace.join("allowed.txt");
        let provider = MockProvider::start(vec![
            write_step(&allowed, "yes\n"),
            Step::Text("done".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut config = kernel_support::config(&sandbox, &provider);
        config.permission_rules = PermissionRules {
            allow: vec!["Write".into()],
            ..PermissionRules::default()
        };
        let mut kernel = RealKernel::start(config, sink).expect("start");
        kernel.run_input("write").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::UiRequest(_) | KernelMsg::RunEnded(_)));
        assert!(
            !inbox
                .seen
                .iter()
                .any(|m| matches!(m, KernelMsg::UiRequest(_))),
            "{:#?}",
            inbox.seen
        );
        assert!(allowed.exists());
    });
}

#[test]
fn a_busy_session_refuses_a_rule_update_and_a_bad_rule_is_rejected() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Stall("thinking".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        let bad = PermissionRules {
            allow: vec!["WebFetch(example.com)".into()],
            ..PermissionRules::default()
        };
        assert!(kernel.update_permission_rules(&bad).is_err());
        kernel.run_input("stall").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::Event(CoreEvent::TextChunk(_))));
        let ok = PermissionRules {
            allow: vec!["Read".into()],
            ..PermissionRules::default()
        };
        assert_eq!(kernel.update_permission_rules(&ok), Err("Busy".into()));
        kernel.abort();
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        assert!(kernel.update_permission_rules(&ok).is_ok());
    });
}

#[test]
fn no_and_deny_for_the_session_refuses_the_tool_for_every_later_call_of_the_same_reply() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let first = sandbox.workspace.join("first.txt");
        let second = sandbox.workspace.join("elsewhere/second.txt");
        let provider = MockProvider::start(vec![
            write_step(&first, "one\n"),
            write_step(&second, "two\n"),
            Step::Text("done".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("write both").expect("run");
        let KernelMsg::UiRequest(UiRequest::Permission(request)) =
            inbox.wait_for(|m| matches!(m, KernelMsg::UiRequest(_) | KernelMsg::RunEnded(_)))
        else {
            panic!("expected a permission request, saw {:#?}", inbox.seen);
        };
        kernel.answer(UiResponse::Permission {
            choice: PermissionChoice::DenySession,
            request_id: request.request_id.clone(),
            policy_generation: request.policy_generation,
            rule_id: request.candidate.as_ref().map(|c| c.rule_id.clone()),
        });
        let KernelMsg::RunEnded(_) =
            inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_) | KernelMsg::UiRequest(_)))
        else {
            panic!("asked again for {:#?}", inbox.seen.last());
        };
        assert!(!first.exists());
        assert!(!second.exists());
    });
}

#[test]
fn oversize_and_too_many_settings_rules_name_the_offending_rule() {
    let run_with_settings = |settings_json: &str| {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().join("home");
        let state = dir.path().join("state");
        std::fs::create_dir_all(&home).unwrap();
        let settings_path = dir.path().join("settings.json");
        std::fs::write(&settings_path, settings_json).unwrap();
        let bin = std::env::var_os("CARGO_BIN_EXE_metacodes-tui")
            .expect("cargo sets CARGO_BIN_EXE_metacodes-tui");
        let mut command = std::process::Command::new(bin);
        command
            .current_dir(dir.path())
            .args([
                "--state-dir",
                &state.display().to_string(),
                "--settings",
                &settings_path.display().to_string(),
                "--no-kitty",
            ])
            .env_clear()
            .env("PATH", std::env::var("PATH").unwrap_or_default())
            .env("HOME", &home)
            .env("USERPROFILE", &home)
            .envs(kernel_support::bundle_tools_env())
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped());
        if let Some(root) = std::env::var_os("SYSTEMROOT") {
            command.env("SYSTEMROOT", root);
        }
        let output = command.output().expect("run metacodes-tui");
        (
            output.status.code().unwrap_or(-1),
            String::from_utf8_lossy(&output.stderr).into_owned(),
            settings_path,
        )
    };

    let big_rule = format!("Bash(echo {})", "a".repeat(64 * 1024));
    let oversize_json = json!({
        "permissions": {
            "allow": ["Read", big_rule]
        }
    })
    .to_string();
    let (code, stderr, path) = run_with_settings(&oversize_json);
    assert_eq!(code, 2, "{stderr}");
    assert!(
        stderr.contains(&path.display().to_string()),
        "expected settings path in stderr, got: {stderr}"
    );
    assert!(
        stderr.contains("permissions.allow rule #2"),
        "expected rule location in stderr, got: {stderr}"
    );
    assert!(
        stderr.contains("Bash(echo aaaa"),
        "expected rule preview in stderr, got: {stderr}"
    );
    assert!(
        stderr.contains("65536"),
        "expected byte limit in stderr, got: {stderr}"
    );

    let many_rules: Vec<String> = (1..=1025).map(|i| format!("Bash(cmd-{i})")).collect();
    let too_many_json = json!({
        "permissions": {
            "deny": many_rules
        }
    })
    .to_string();
    let (code, stderr, path) = run_with_settings(&too_many_json);
    assert_eq!(code, 2, "{stderr}");
    assert!(
        stderr.contains(&path.display().to_string()),
        "expected settings path in stderr, got: {stderr}"
    );
    assert!(
        stderr.contains("permissions.deny rule #1025"),
        "expected rule location in stderr, got: {stderr}"
    );
    assert!(
        stderr.contains("Bash(cmd-1025)"),
        "expected rule preview in stderr, got: {stderr}"
    );
    assert!(
        stderr.contains("1024"),
        "expected rule count limit in stderr, got: {stderr}"
    );
}
