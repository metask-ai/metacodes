mod common;

use std::path::Path;
use std::process::Command;
use std::time::Duration;

use common::*;
use metacodes_tui::app::UiState;
use metacodes_tui::app::startup;
use metacodes_tui::kernel::SessionInfo;

fn info(model_line: &str) -> SessionInfo {
    SessionInfo {
        version: "0.15.1-dev".into(),
        model: "claude-x".into(),
        model_line: model_line.into(),
        cwd: "/work/project".into(),
        permission_mode: "default".into(),
        ..Default::default()
    }
}

fn git(dir: &Path, args: &[&str]) {
    let status = Command::new("git")
        .args(["-c", "user.name=t", "-c", "user.email=t@example.test"])
        .args(args)
        .current_dir(dir)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("HOME", dir)
        .status()
        .unwrap();
    assert!(status.success());
}

fn repo_with_commit(file: &str) -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    git(dir.path(), &["init", "-q"]);
    std::fs::write(dir.path().join(file), "x").unwrap();
    git(dir.path(), &["add", file]);
    git(dir.path(), &["commit", "-q", "-m", "first"]);
    dir
}

#[test]
fn banner_version_comes_from_the_zig_version_file() {
    let text = std::fs::read_to_string(repo_root().join("packages/base/src/version.zig")).unwrap();
    let semver = text
        .lines()
        .find_map(|l| l.trim().strip_prefix("pub const semver = \""))
        .and_then(|r| r.split('"').next())
        .unwrap();
    use metacodes_tui::kernel::Kernel;
    let kernel = metacodes_tui::kernel::fake::FakeKernel::new(
        metacodes_tui::kernel::fake::Script::parse("").unwrap(),
        metacodes_tui::kernel::fake::Pace::Manual,
        std::sync::Arc::new(|_| {}),
    );
    assert_eq!(kernel.session_info().version, semver);
    let state = UiState::new(kernel.session_info(), 80, 24);
    let rows = state.transcript.plain_lines(80);
    assert!(
        rows[0].starts_with(&format!("╭─ metacodes v{semver} ─")),
        "{rows:#?}"
    );
}

#[test]
fn model_line_says_where_the_key_came_from_or_that_none_is_set() {
    assert_eq!(
        startup::model_line("claude-x", Some("from shell"), true),
        "claude-x · from shell"
    );
    assert_eq!(startup::model_line("claude-x", None, true), "claude-x");
    assert_eq!(
        startup::model_line("claude-x", Some("from shell"), false),
        "not set — /login, or configure .env"
    );
}

#[test]
fn an_unconfigured_start_gets_the_first_start_notice() {
    assert_eq!(
        startup::first_start_notice(Some(Path::new("/state"))),
        "To start: /login signs in to Metask, or put your own provider key in /state/.env and restart.\nHow to: https://github.com/metask-ai/metacodes/blob/main/doc/LOCAL_CONFIG.md"
    );
    assert_eq!(
        startup::first_start_notice(None),
        "To start: /login signs in to Metask.\nHow to: https://github.com/metask-ai/metacodes/blob/main/doc/LOCAL_CONFIG.md"
    );
    let mut state = UiState::new(info(startup::NOT_SET_LINE), 120, 24);
    state.state_root = Some("/state".into());
    assert!(startup::starts_unconfigured(&state));
    startup::push_first_start_notice(&mut state);
    let rows = state.transcript.plain_lines(120);
    assert!(
        rows.iter()
            .any(|r| r.starts_with("│  not set — /login, or configure .env")),
        "{rows:#?}"
    );
    assert!(
        rows.iter()
            .any(|r| r.starts_with("To start: /login signs in to Metask"))
    );
    assert!(rows.iter().any(|r| r.starts_with("How to: https://")));
    let bound = UiState::new(info("claude-x · from shell"), 80, 24);
    assert!(!startup::starts_unconfigured(&bound));
}

#[test]
fn suggestion_names_the_first_file_of_the_last_commit() {
    assert_eq!(
        startup::suggestion_from_git("\n  src/main.rs\nREADME.md\n").as_deref(),
        Some("  suggestion: explain or improve src/main.rs")
    );
    assert_eq!(startup::suggestion_from_git("\n\n"), None);
    let dir = repo_with_commit("notes.md");
    let mut git = startup::SuggestionGit::start(dir.path());
    let out = git.take(Duration::from_secs(10)).expect("git answered");
    let mut state = UiState::new(info("m"), 80, 24);
    startup::push_suggestion(&mut state, &out);
    let rows = state.transcript.plain_lines(80);
    assert!(
        rows.iter()
            .any(|r| r == "  suggestion: explain or improve notes.md"),
        "{rows:#?}"
    );
    let plain = tempfile::tempdir().unwrap();
    let mut none = startup::SuggestionGit::start(plain.path());
    assert_eq!(none.take(Duration::from_secs(10)), None);
    assert_eq!(startup::SuggestionGit::off().take(Duration::ZERO), None);
}

#[test]
fn a_started_session_shows_the_suggestion_under_the_banner() {
    let dir = repo_with_commit("lib.rs");
    let script = dir.path().join("demo.script");
    std::fs::write(&script, "user hi\n").unwrap();
    let spec = Spawn {
        program: BIN,
        args: vec![
            "--demo-script".into(),
            script.to_string_lossy().into_owned(),
        ],
        cols: 80,
        rows: 24,
        answers: Answers {
            kitty: false,
            da1: true,
        },
        env: vec![("GIT_CONFIG_NOSYSTEM".to_string(), "1".to_string())],
    };
    let mut s = Session::start(spec, dir);
    s.wait_for("suggestion", |s| {
        s.lines()
            .iter()
            .any(|l| l == "  suggestion: explain or improve lib.rs")
    });
    let lines = s.lines();
    let banner_end = lines.iter().position(|l| l.starts_with("╰")).unwrap();
    assert_eq!(
        lines[banner_end + 2],
        "  suggestion: explain or improve lib.rs"
    );
}
