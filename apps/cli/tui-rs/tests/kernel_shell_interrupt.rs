#![cfg(feature = "kernel")]

mod common;
mod kernel_support;

use std::time::Duration;

use common::*;
use kernel_support::MockProvider;

const ESC: &[u8] = b"\x1b";

fn screen_has(s: &Session, needle: &str) -> bool {
    s.lines().iter().any(|l| l.contains(needle))
}

fn kernel_spawn(provider: &MockProvider, state: &std::path::Path) -> Spawn<'static> {
    Spawn {
        program: BIN,
        args: vec![
            "--provider".to_string(),
            "anthropic".to_string(),
            "--base-url".to_string(),
            provider.url.clone(),
            "--model".to_string(),
            "mock-model".to_string(),
            "--api-key".to_string(),
            "test-key".to_string(),
            "--state-dir".to_string(),
            state.display().to_string(),
            "--no-kitty".to_string(),
            "--permission".to_string(),
            "bypass".to_string(),
        ],
        cols: 100,
        rows: 30,
        answers: Default::default(),
        env: std::iter::once((MARKS_ENV.to_string(), "1".to_string()))
            .chain(kernel_support::bundle_tools_env())
            .collect(),
    }
}

fn enter_shell(s: &mut Session, command: &str) {
    s.send(b"!");
    s.wait_for("shell prompt", |s| {
        s.lines().iter().any(|l| l.starts_with("! "))
    });
    s.send(&bracketed_paste(command));
    s.wait_for("shell draft", |s| s.draft_lines().concat() == command);
    s.send(ENTER);
}

fn quit(s: &mut Session) {
    s.send(CTRL_C);
    s.wait_for("exit hint", |s| {
        s.footer().contains("Press Ctrl-C again to exit")
    });
    s.send(CTRL_C);
    let (code, signal) = s.wait_end();
    assert_eq!(
        (code, signal.as_deref()),
        (0, None),
        "unexpected exit\n{}",
        s.dump()
    );
}

#[test]
#[cfg(unix)]
fn escape_interrupts_a_running_bang_shell_command() {
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(Vec::new());
    let mut s = Session::start(kernel_spawn(&provider, state.path()), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));

    enter_shell(&mut s, "sleep 20");
    s.settle(Duration::from_millis(1500));
    s.send(ESC);

    let interrupted = s.try_wait_for(Duration::from_secs(5), |s| screen_has(s, "Interrupted"));
    assert!(
        interrupted,
        "expected !sleep 20 to be interrupted by Esc within 5s\n{}",
        s.dump()
    );
    assert!(
        !screen_has(&s, "Still running in the background"),
        "shell command auto-backgrounded instead of interrupting\n{}",
        s.dump()
    );
    s.wait_for("back to input", |s| s.status().contains("input"));

    enter_shell(&mut s, "echo after-esc");
    s.wait_for("follow-up shell output", |s| screen_has(s, "after-esc"));
    s.wait_for("idle after follow-up", |s| s.status().contains("input"));
    quit(&mut s);
}

#[test]
#[cfg(unix)]
fn ctrl_c_interrupts_a_running_bang_shell_command() {
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(Vec::new());
    let mut s = Session::start(kernel_spawn(&provider, state.path()), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));

    enter_shell(&mut s, "sleep 20");
    s.settle(Duration::from_millis(1500));
    s.send(CTRL_C);

    let interrupted = s.try_wait_for(Duration::from_secs(5), |s| screen_has(s, "Interrupted"));
    assert!(
        interrupted,
        "expected !sleep 20 to be interrupted by Ctrl+C within 5s\n{}",
        s.dump()
    );
    assert!(
        !screen_has(&s, "Still running in the background"),
        "shell command auto-backgrounded instead of interrupting\n{}",
        s.dump()
    );
    s.wait_for("back to input", |s| s.status().contains("input"));

    enter_shell(&mut s, "echo after-ctrl-c");
    s.wait_for("follow-up shell output", |s| screen_has(s, "after-ctrl-c"));
    s.wait_for("idle after follow-up", |s| s.status().contains("input"));
    quit(&mut s);
}
