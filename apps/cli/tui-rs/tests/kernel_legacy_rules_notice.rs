#![cfg(feature = "kernel")]

mod common;
mod kernel_support;

use std::io::Write;
use std::process::Command;
use std::process::Stdio;

use common::BIN;
use kernel_support::MockProvider;
use kernel_support::Step;
use serde_json::json;

struct Ran {
    made: bool,
    stdout: String,
    stderr: String,
}

fn run_touch(config: Option<&str>, settings: Option<&str>) -> Ran {
    run_touch_told(config, settings, None)
}

fn run_touch_told(config: Option<&str>, settings: Option<&str>, sandbox: Option<&str>) -> Ran {
    let state = tempfile::tempdir().expect("state");
    let home = tempfile::tempdir().expect("home");
    let work = tempfile::tempdir().expect("workspace");
    if let Some(text) = config {
        std::fs::write(state.path().join("config.json"), text).expect("config");
    }
    if let Some(text) = settings {
        let dir = home.path().join(".claude");
        std::fs::create_dir_all(&dir).expect("settings dir");
        std::fs::write(dir.join("settings.json"), text).expect("settings");
    }
    let provider = MockProvider::start(vec![
        Step::Tool("Bash".into(), json!({"command": "touch made.txt"})),
        Step::Text("finished".into()),
    ]);
    let mut child = Command::new(BIN)
        .args([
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
        ])
        .env_clear()
        .env("HOME", home.path())
        .env("METACODES_HOME", state.path())
        .env("TERM", "dumb")
        .envs(kernel_support::bundle_tools_env())
        .envs(sandbox.map(|told| (metacodes_tui::app::startup::SANDBOX_UNUSED_ENV, told)))
        .current_dir(work.path())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn");
    let mut stdin = child.stdin.take().expect("stdin");
    match stdin.write_all(b"go\n") {
        Ok(()) => {}
        Err(err) if err.kind() == std::io::ErrorKind::BrokenPipe => {}
        Err(err) => panic!("write: {err}"),
    }
    match stdin.flush() {
        Ok(()) => {}
        Err(err) if err.kind() == std::io::ErrorKind::BrokenPipe => {}
        Err(err) => panic!("flush: {err}"),
    }
    drop(stdin);
    let out = child.wait_with_output().expect("run");
    let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
    let stderr = String::from_utf8_lossy(&out.stderr).into_owned();
    assert!(out.status.success(), "{stdout}{stderr}");
    assert!(stdout.contains("finished"), "{stdout}{stderr}");
    Ran {
        made: work.path().join("made.txt").exists(),
        stdout,
        stderr,
    }
}

#[test]
fn a_config_json_deny_rule_is_reported_as_not_enforced_and_its_rewrite_is_enforced() {
    let old = r#"{"permission_rules":[{"match":{"tool":"Bash","command_prefix":"touch "},"decision":"deny"}]}"#;
    let new = r#"{"permissions":{"deny":["Bash(touch *)"]}}"#;

    let ran = run_touch(Some(old), None);
    assert!(ran.made, "{}{}", ran.stdout, ran.stderr);
    let warned = |text: &str| text.matches("not enforced in the interactive").count();
    assert_eq!(warned(&ran.stderr), 1, "{}", ran.stderr);
    assert_eq!(warned(&ran.stdout), 0, "{}", ran.stdout);

    let ran = run_touch(None, Some(new));
    assert!(!ran.made, "{}{}", ran.stdout, ran.stderr);
    assert_eq!(warned(&ran.stderr), 0, "{}", ran.stderr);
}

#[test]
fn a_sandbox_the_settings_turn_on_is_said_once_not_to_be_used_and_commands_run() {
    let notice = metacodes_tui::app::startup::SANDBOX_UNUSED;
    for (told, times) in [(Some("1"), 1), (None, 0)] {
        let ran = run_touch_told(None, None, told);
        assert!(ran.made, "{}{}", ran.stdout, ran.stderr);
        assert_eq!(ran.stderr.matches(notice).count(), times, "{}", ran.stderr);
        assert_eq!(ran.stdout.matches(notice).count(), 0, "{}", ran.stdout);
    }
}
