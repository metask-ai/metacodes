mod common;

use std::path::Path;
use std::process::Command;
use std::time::Duration;

use common::*;
use metacodes_tui::app::UiState;
use metacodes_tui::app::startup;
use metacodes_tui::kernel::SessionInfo;
use unicode_width::UnicodeWidthStr;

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

const LEAD: &str = "  suggestion: explain or improve ";
const WIDE_NAME: &str = "这是一个放不进八十列终端一行里的很长很长的中文文件名称.md";

fn suggestion_rows(state: &UiState, cols: u16) -> Vec<String> {
    let rows = state.transcript.plain_lines(cols);
    let banner_end = rows.iter().position(|r| r.starts_with('╰')).unwrap();
    rows[banner_end + 2..].to_vec()
}

fn rows_for(git_out: &str, cols: u16) -> Vec<String> {
    let mut state = UiState::new(info("m"), cols, 24);
    startup::push_suggestion(&mut state, git_out);
    suggestion_rows(&state, cols)
}

fn one_row(name: &str) -> Vec<String> {
    vec![format!("{LEAD}{name}"), String::new()]
}

fn repo_with_commit(file: &str) -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    git(dir.path(), &["init", "-q"]);
    let path = dir.path().join(file);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, "x").unwrap();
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
        format!(
            "To start: /login signs in to Metask, or put your own provider key in {} and restart.\nHow to: https://github.com/metask-ai/metacodes/blob/main/doc/LOCAL_CONFIG.md",
            Path::new("/state").join(".env").display()
        )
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
        startup::suggested_file("\n  src/main.rs\nREADME.md\n"),
        Some("src/main.rs")
    );
    assert_eq!(startup::suggested_file("\n\n"), None);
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

#[cfg(unix)]
fn answering_git(dir: &Path, file: &str) -> (String, String) {
    let bin = dir.join("fake-bin");
    std::fs::create_dir_all(&bin).unwrap();
    runnable::script(&bin.join("git"), &format!("printf '%s\\n' '{file}'\n"));
    (
        "PATH".to_string(),
        format!(
            "{}:{}",
            bin.display(),
            std::env::var("PATH").unwrap_or_default()
        ),
    )
}

#[cfg(unix)]
#[test]
fn a_started_session_shows_the_suggestion_under_the_banner() {
    let dir = tempfile::tempdir().unwrap();
    let fake_git = answering_git(dir.path(), "lib.rs");
    let script = dir.path().join("demo.script");
    std::fs::write(&script, "user hi\n").unwrap();
    let spec = Spawn {
        program: common::bin(),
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
        env: vec![fake_git],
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

#[test]
fn the_suggestion_keeps_to_one_row_of_an_80_column_screen() {
    assert_eq!(LEAD.width(), 33);
    assert_eq!(
        rows_for("src/recent_change.zig\n", 80),
        one_row("src/recent_change.zig")
    );

    let fills_the_row = format!("dir/{}", "a".repeat(42));
    assert_eq!(LEAD.width() + fills_the_row.width(), 79);
    assert_eq!(rows_for(&fills_the_row, 80), one_row(&fills_the_row));
    let one_column_over = format!("dir/{}", "a".repeat(43));
    assert_eq!(rows_for(&one_column_over, 80), one_row(&"a".repeat(43)));

    let long_path = "apps/cli/src/app/terminal_setup/apple_terminal.zig";
    assert_eq!(rows_for(long_path, 80), one_row("apple_terminal.zig"));

    let long_name = "a_file_name_far_too_long_for_one_row_of_an_eighty_column_terminal.zig";
    let cut = rows_for(&format!("notes/{long_name}"), 80);
    assert_eq!(cut, one_row(&format!("{}…", &long_name[..45])));
    assert_eq!(cut[0].width(), 79);

    let wide = rows_for(&format!("笔记/{WIDE_NAME}"), 80);
    let kept: String = WIDE_NAME.chars().take(22).collect();
    assert_eq!(wide, one_row(&format!("{kept}…")));
    assert_eq!(wide[0].width(), 78);
}

#[test]
fn the_suggestion_is_fitted_again_at_each_width() {
    let path = format!("笔记/{WIDE_NAME}");
    let mut state = UiState::new(info("m"), 80, 24);
    startup::push_suggestion(&mut state, &path);
    let at_80: String = WIDE_NAME.chars().take(22).collect();
    assert_eq!(suggestion_rows(&state, 80), one_row(&format!("{at_80}…")));
    assert_eq!(suggestion_rows(&state, 120), one_row(&path));
    let at_60: String = WIDE_NAME.chars().take(12).collect();
    assert_eq!(suggestion_rows(&state, 60), one_row(&format!("{at_60}…")));
    assert_eq!(suggestion_rows(&state, 37), one_row("这…"));
    assert_eq!(suggestion_rows(&state, 36), Vec::<String>::new());
    assert_eq!(suggestion_rows(&state, 80), one_row(&format!("{at_80}…")));
}

#[test]
fn a_path_git_put_in_quotes_shows_its_file_name_and_no_part_of_an_escape() {
    let short = "\"notes/tab\\there.zig\"";
    assert_eq!(rows_for(short, 80), one_row(short));

    let octal = format!("\"notes/x{}.zig\"", "\\033".repeat(20));
    assert_eq!(
        rows_for(&octal, 80),
        one_row(&format!("\"x{}…", "\\033".repeat(10)))
    );

    let tabs = format!("\"notes/x{}.zig\"", "\\t".repeat(30));
    assert_eq!(
        rows_for(&tabs, 80),
        one_row(&format!("\"x{}…", "\\t".repeat(21)))
    );

    let name_fits = format!("\"{}/a\\\"b.zig\"", "d".repeat(60));
    assert_eq!(rows_for(&name_fits, 80), one_row("\"a\\\"b.zig\""));

    let mixed = format!("\"笔记/{}\\t.md\"", "文".repeat(30));
    assert_eq!(
        rows_for(&mixed, 80),
        one_row(&format!("\"{}…", "文".repeat(22)))
    );

    let no_whole_escape = format!("\"notes/{}.zig\"", "\\033".repeat(20));
    assert_eq!(rows_for(&no_whole_escape, 38), Vec::<String>::new());
}

#[test]
fn a_name_with_a_control_character_gives_no_suggestion() {
    assert_eq!(rows_for("c1\u{9b}31m.txt\n", 80), Vec::<String>::new());
    assert_eq!(rows_for("esc\u{1b}[31m.txt\n", 80), Vec::<String>::new());
    assert_eq!(rows_for("del\u{7f}.txt\n", 80), Vec::<String>::new());
}

#[cfg(unix)]
#[test]
fn a_long_chinese_file_name_takes_one_row_and_follows_the_width() {
    let dir = tempfile::tempdir().unwrap();
    let fake_git = answering_git(dir.path(), &format!("笔记/{WIDE_NAME}"));
    let script = dir.path().join("demo.script");
    std::fs::write(&script, "user hi\n").unwrap();
    let spec = Spawn {
        program: common::bin(),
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
        env: vec![fake_git, (MARKS_ENV.to_string(), "1".to_string())],
    };
    let mut s = Session::start(spec, dir);
    s.wait_for("suggestion", |s| {
        s.lines().iter().any(|l| l.starts_with(LEAD))
    });
    let under_the_banner = |s: &Session| {
        let lines = s.lines();
        let at = lines.iter().position(|l| l.starts_with(LEAD)).unwrap();
        lines[at..at + 2].to_vec()
    };
    let at_80: String = WIDE_NAME.chars().take(22).collect();
    assert_eq!(
        under_the_banner(&s),
        one_row(&format!("{at_80}…")),
        "{}",
        s.dump()
    );
    s.resize(120, 24);
    assert_eq!(
        under_the_banner(&s),
        one_row(&format!("笔记/{WIDE_NAME}")),
        "{}",
        s.dump()
    );
    s.resize(60, 24);
    let at_60: String = WIDE_NAME.chars().take(12).collect();
    assert_eq!(
        under_the_banner(&s),
        one_row(&format!("{at_60}…")),
        "{}",
        s.dump()
    );
}

#[cfg(unix)]
fn git_blocks_in(dir: &Path) {
    let git = dir.join(".git");
    std::fs::create_dir_all(git.join("objects")).unwrap();
    std::fs::create_dir_all(git.join("refs")).unwrap();
    let head = std::ffi::CString::new(git.join("HEAD").to_str().unwrap()).unwrap();
    assert_eq!(unsafe { libc::mkfifo(head.as_ptr(), 0o600) }, 0);
}

#[cfg(unix)]
fn git_waits_in(dir: &Path) -> bool {
    use std::os::unix::fs::OpenOptionsExt;
    std::fs::OpenOptions::new()
        .write(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(dir.join(".git").join("HEAD"))
        .is_ok()
}

#[cfg(unix)]
fn behind_a_shell(spec: &mut Spawn<'_>) {
    let mut args = vec![
        "-c".to_string(),
        "\"$0\" \"$@\"; echo; echo tui-ended-$?; sleep 3".to_string(),
        common::bin().to_string(),
    ];
    args.append(&mut spec.args);
    spec.program = "/bin/sh";
    spec.args = args;
}

#[cfg(unix)]
fn slow_git_session() -> Session {
    let (mut spec, dir) = Spawn::demo("await-input\nassistant hello\nend\n", 80, 24);
    git_blocks_in(dir.path());
    behind_a_shell(&mut spec);
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.first_frame_at.is_some());
    s.wait_for("the empty input box", |s| s.draft_lines() == [""]);
    s
}

#[cfg(unix)]
#[test]
fn a_slow_git_does_not_hold_back_the_first_prompt() {
    if which("git").is_none() {
        return;
    }
    let mut s = slow_git_session();
    let first = s.first_frame_at.unwrap();
    assert!(first < Duration::from_secs(4), "{first:?}");
    s.send(b"typed");
    s.wait_for("typing", |s| s.draft_lines() == ["typed"]);
    s.settle(Duration::from_millis(1800).saturating_sub(s.started.elapsed()));
    assert!(
        !s.lines().iter().any(|l| l.contains("suggestion:")),
        "{}",
        s.dump()
    );
    assert!(
        git_waits_in(s.dir.path()),
        "git was stopped when the prompt gave up on it"
    );
}

#[cfg(unix)]
#[test]
fn a_git_still_waiting_is_stopped_when_the_tui_ends() {
    if which("git").is_none() {
        return;
    }
    let mut s = slow_git_session();
    s.send(CTRL_C);
    s.settle(Duration::from_millis(100));
    s.send(CTRL_C);
    s.wait_for("the TUI ended", |s| find(&s.raw, b"tui-ended-0").is_some());
    s.settle(Duration::from_millis(300));
    assert!(
        !git_waits_in(s.dir.path()),
        "the TUI ended and left its git running"
    );
    s.wait_exit();
}

#[cfg(unix)]
#[test]
fn a_process_the_startup_git_started_is_stopped_with_it_when_the_tui_ends() {
    let (mut spec, dir) = Spawn::demo("await-input\nassistant hello\nend\n", 80, 24);
    let bin = dir.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let pid_file = dir.path().join("helper.pid");
    runnable::script(
        &bin.join("git"),
        &format!("sleep 30 &\necho $! > '{}'\nwait\n", pid_file.display()),
    );
    let path = format!(
        "{}:{}",
        bin.display(),
        std::env::var("PATH").unwrap_or_default()
    );
    spec.env.push(("PATH".into(), path));
    behind_a_shell(&mut spec);
    let mut s = Session::start(spec, dir);
    s.wait_for("the empty input box", |s| s.draft_lines() == [""]);
    s.wait_for("the helper started", |s| {
        std::fs::read_to_string(s.dir.path().join("helper.pid"))
            .is_ok_and(|t| t.trim().parse::<i32>().is_ok())
    });
    let helper: libc::pid_t = std::fs::read_to_string(s.dir.path().join("helper.pid"))
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    s.send(CTRL_C);
    s.settle(Duration::from_millis(100));
    s.send(CTRL_C);
    s.wait_for("the TUI ended", |s| find(&s.raw, b"tui-ended-0").is_some());
    s.settle(Duration::from_millis(300));
    let alive = unsafe { libc::kill(helper, 0) } == 0;
    if alive {
        unsafe {
            libc::kill(helper, libc::SIGKILL);
        }
    }
    assert!(!alive, "the TUI ended and left git's own child running");
    s.wait_exit();
}
