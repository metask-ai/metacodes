#![cfg(feature = "kernel")]

mod common;
mod kernel_support;

use common::*;
use kernel_support::MockProvider;
use kernel_support::Step;
use serde_json::json;

fn screen_has(s: &Session, needle: &str) -> bool {
    s.lines().iter().any(|l| l.contains(needle))
}

fn boxed_text(lines: &[String]) -> String {
    lines
        .iter()
        .filter_map(|l| {
            let inner = l.trim_start().strip_prefix('│')?;
            let inner = inner.trim_end();
            let inner = inner.strip_suffix('│').unwrap_or(inner);
            Some(
                inner
                    .strip_prefix(' ')
                    .unwrap_or(inner)
                    .trim_end()
                    .to_string(),
            )
        })
        .collect()
}

#[test]
fn a_path_folded_inside_a_box_reads_whole() {
    let lines: Vec<String> = [
        "╭─ Permission required ───────────",
        "│ Write                                                            │",
        "│ {\"content\":\"from the tui\\n\",\"file_path\":\"/tmp/.tmpUjgwxr/note.tx │",
        "│ t\"}                                                              │",
        "╰──────────────────────────────────",
    ]
    .map(str::to_string)
    .to_vec();
    assert!(!lines.iter().any(|l| l.contains("note.txt")));
    assert!(boxed_text(&lines).contains("\"file_path\":\"/tmp/.tmpUjgwxr/note.txt\"}"));
}

fn kernel_spawn(
    provider: &MockProvider,
    state: &std::path::Path,
    resume: Option<&str>,
) -> Spawn<'static> {
    let mut args = vec![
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
        "default".to_string(),
    ];
    if let Some(id) = resume {
        args.push("--resume".to_string());
        args.push(id.to_string());
    }
    Spawn {
        program: BIN,
        args,
        cols: 80,
        rows: 24,
        answers: Default::default(),
        env: std::iter::once((MARKS_ENV.to_string(), "1".to_string()))
            .chain(kernel_support::bundle_tools_env())
            .collect(),
    }
}

fn quit(s: &mut Session) {
    s.send(CTRL_C);
    s.wait_for("exit hint", |s| {
        s.footer().contains("Press Ctrl-C again to exit")
    });
    s.send(CTRL_C);
    assert_eq!(s.wait_exit(), 0);
    assert!(
        !s.screen().alternate_screen(),
        "still on the alternate screen"
    );
}

#[test]
fn real_kernel_conversation_with_permission_through_the_ui() {
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let workspace = dir.path().canonicalize().expect("canonical");
    let target = workspace.join("note.txt");
    let provider = MockProvider::start(vec![
        Step::Text("先打个招呼。".into()),
        Step::Tool(
            "Write".into(),
            json!({"file_path": target.display().to_string(), "content": "from the tui\n"}),
        ),
        Step::Text("写好了。".into()),
    ]);
    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    assert!(screen_has(&s, "mock-model"), "{}", s.dump());

    s.send_slowly(&[b"h", b"i"]);
    s.wait_for("draft", |s| s.draft_lines().concat() == "hi");
    s.send(ENTER);
    s.wait_for("answer", |s| screen_has(s, "⏺ 先打个招呼。"));
    s.wait_for("back to input", |s| s.status().contains("input"));

    s.send_slowly(&[b"w", b"r", b"i", b"t", b"e"]);
    s.wait_for("draft", |s| s.draft_lines().concat() == "write");
    s.send(ENTER);
    s.wait_for("permission box", |s| s.status().contains("dialog"));
    assert!(screen_has(&s, "Permission required"), "{}", s.dump());
    assert!(
        boxed_text(&s.lines()).contains(&target.display().to_string()),
        "{}",
        s.dump()
    );
    assert!(!target.exists());
    std::thread::sleep(std::time::Duration::from_millis(450));
    s.send(b"y");
    s.wait_for("final answer", |s| screen_has(s, "⏺ 写好了。"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    assert!(screen_has(&s, "⏺ Write(note.txt)"), "{}", s.dump());
    assert!(screen_has(&s, "Wrote 1 line to note.txt"), "{}", s.dump());
    assert_eq!(
        std::fs::read_to_string(&target).expect("written"),
        "from the tui\n"
    );
    s.save_raw("kernel-e2e-permission.bytes");
    quit(&mut s);

    let main_screen = s.lines().join("\n");
    assert!(main_screen.contains("❯ hi"), "{main_screen}");
    assert!(main_screen.contains("⏺ 写好了。"), "{main_screen}");
    assert!(
        main_screen.contains("Resume this session with:"),
        "{main_screen}"
    );
    assert!(
        main_screen.contains("metacodes --state-dir ") && main_screen.contains(" --resume "),
        "{main_screen}"
    );
    assert_eq!(provider.bodies().len(), 3);
}

#[test]
fn real_kernel_interrupt_and_resume_through_the_ui() {
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![
        Step::Stall("想一想".into()),
        Step::Text("第一轮的回答".into()),
        Step::Text("记得上一轮".into()),
    ]);
    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    s.send_slowly(&[b"a"]);
    s.wait_for("draft", |s| s.draft_lines().concat() == "a");
    s.send(ENTER);
    s.wait_for("partial", |s| screen_has(s, "想一想"));
    assert!(s.status().contains("generating"), "{}", s.dump());
    s.send(b"\x1b");
    s.wait_for("interrupted", |s| s.status().contains("input"));

    s.send_slowly(&[b"b"]);
    s.wait_for("draft", |s| s.draft_lines().concat() == "b");
    s.send(ENTER);
    s.wait_for("answer", |s| screen_has(s, "⏺ 第一轮的回答"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    let dir = std::mem::replace(&mut s.dir, tempfile::tempdir().expect("swap"));
    quit(&mut s);
    drop(s);

    let workspace = dir.path().canonicalize().expect("canonical");
    let project = std::fs::read_dir(state.path().join("projects"))
        .expect("projects dir")
        .flatten()
        .next()
        .expect("one project")
        .path();
    let session_id = std::fs::read_dir(&project)
        .expect("sessions")
        .flatten()
        .find(|e| e.path().join("transcript.jsonl").is_file())
        .expect("saved session")
        .file_name()
        .to_string_lossy()
        .into_owned();
    assert_eq!(session_id.len(), 24, "{session_id}");
    assert!(workspace.is_dir());

    let mut s = Session::start(
        kernel_spawn(&provider, state.path(), Some(&session_id)),
        dir,
    );
    s.wait_for("first frame", |s| s.status().contains("input"));
    assert!(screen_has(&s, "❯ b"), "{}", s.dump());
    assert!(!screen_has(&s, "system-reminder"), "{}", s.dump());
    assert!(screen_has(&s, "⏺ 第一轮的回答"), "{}", s.dump());
    s.send_slowly(&[b"c"]);
    s.wait_for("draft", |s| s.draft_lines().concat() == "c");
    s.send(ENTER);
    s.wait_for("answer", |s| screen_has(s, "⏺ 记得上一轮"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    quit(&mut s);

    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 3);
    let texts = kernel_support::user_texts(&bodies[2]);
    assert!(
        texts.iter().any(|t| t.contains("第一轮的回答")),
        "{texts:#?}"
    );
}

fn type_line(s: &mut Session, text: &str) {
    let keys: Vec<Vec<u8>> = text.chars().map(|c| c.to_string().into_bytes()).collect();
    let refs: Vec<&[u8]> = keys.iter().map(|k| k.as_slice()).collect();
    s.send_slowly(&refs);
    s.wait_for("draft", |s| s.draft_lines().concat() == text);
    s.send(ENTER);
}

#[test]
fn clear_starts_a_new_kernel_session() {
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![
        Step::Text("记住了".into()),
        Step::Text("新的开始".into()),
    ]);
    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    type_line(&mut s, "pineapple");
    s.wait_for("answer", |s| screen_has(s, "⏺ 记住了"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    type_line(&mut s, "/clear");
    s.wait_for("cleared", |s| !screen_has(s, "⏺ 记住了"));
    type_line(&mut s, "mango");
    s.wait_for("answer", |s| screen_has(s, "⏺ 新的开始"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    quit(&mut s);

    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 2);
    let texts = kernel_support::user_texts(&bodies[1]);
    assert!(texts.iter().any(|t| t.contains("mango")), "{texts:#?}");
    assert!(!texts.iter().any(|t| t.contains("pineapple")), "{texts:#?}");
}

#[test]
fn a_line_feed_between_two_letters_is_a_line_break_and_enter_sends_one_message() {
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![Step::Text("两行都到了".into())]);
    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    s.send_slowly(&[b"a", b"\n", b"b"]);
    s.wait_for("two-line draft", |s| s.draft_lines() == ["a", "b"]);
    assert!(provider.bodies().is_empty(), "{}", s.dump());
    s.send(ENTER);
    s.wait_for("answer", |s| screen_has(s, "⏺ 两行都到了"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    quit(&mut s);

    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 1);
    let texts = kernel_support::user_texts(&bodies[0]);
    assert!(texts.iter().any(|t| t == "a\nb"), "{texts:#?}");
}

#[test]
fn a_piped_line_ending_in_a_line_feed_is_sent_as_one_message() {
    use std::io::Write;
    let state = tempfile::tempdir().expect("state");
    let home = tempfile::tempdir().expect("home");
    let work = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![Step::Text("piped reply".into())]);
    let mut child = std::process::Command::new(BIN)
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
        .env("TERM", "xterm-256color")
        .envs(kernel_support::bundle_tools_env())
        .current_dir(work.path())
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("spawn");
    child
        .stdin
        .take()
        .expect("stdin")
        .write_all(b"hi\n")
        .expect("write");
    let out = child.wait_with_output().expect("run");
    let shown = format!(
        "{}{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(out.status.success(), "{shown}");
    assert!(shown.contains("piped reply"), "{shown}");
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 1, "{shown}");
    let texts = kernel_support::user_texts(&bodies[0]);
    assert!(texts.iter().any(|t| t == "hi"), "{texts:#?}");
}

fn bin_layout(with_rg: bool) -> (tempfile::TempDir, String) {
    bin_layout_with(with_rg, false)
}

fn bin_layout_with(with_rg: bool, with_cli: bool) -> (tempfile::TempDir, String) {
    let layout = tempfile::tempdir().expect("layout");
    let bin = layout.path().join("bin");
    std::fs::create_dir_all(&bin).expect("bin");
    let program = bin.join("metacodes-tui");
    runnable::copy(std::path::Path::new(BIN), &program);
    let bundle = kernel_support::bundle_bin();
    let mut tools = vec!["metacodes-fs-helper"];
    if with_rg {
        tools.push("rg");
    }
    for tool in tools {
        runnable::copy(&bundle.join(tool), &bin.join(tool));
    }
    if with_cli {
        runnable::script(&bin.join("metacodes"), "exit 0\n");
    }
    (layout, program.display().to_string())
}

#[test]
fn a_tui_in_the_bin_directory_finds_the_bundled_rg_without_path() {
    let (_layout, program) = bin_layout(true);
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let workspace = dir.path().canonicalize().expect("canonical");
    std::fs::write(workspace.join("hay.txt"), "needle-in-hay\n").expect("hay");
    let provider = MockProvider::start(vec![
        Step::Tool(
            "Grep".into(),
            json!({"pattern": "needle-in-hay", "path": workspace.display().to_string()}),
        ),
        Step::Text("找完了。".into()),
    ]);
    let mut spec = kernel_spawn(&provider, state.path(), None);
    spec.program = &program;
    spec.env = vec![
        (MARKS_ENV.to_string(), "1".to_string()),
        ("PATH".to_string(), kernel_support::SYSTEM_PATH.to_string()),
    ];
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    s.send_slowly(&[b"g", b"o"]);
    s.wait_for("draft", |s| s.draft_lines().concat() == "go");
    s.send(ENTER);
    s.wait_for("final answer", |s| screen_has(s, "⏺ 找完了。"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    quit(&mut s);
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 2);
    let sent = bodies[1]["messages"].to_string();
    assert!(sent.contains("hay.txt"), "{sent}");
    assert!(!sent.contains("ripgrep"), "{sent}");
}

#[test]
fn without_rg_beside_it_the_start_names_the_missing_ripgrep() {
    let (_layout, program) = bin_layout(false);
    let state = tempfile::tempdir().expect("state");
    let home = tempfile::tempdir().expect("home");
    let provider = MockProvider::start(Vec::new());
    let out = std::process::Command::new(&program)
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
        .env("PATH", kernel_support::SYSTEM_PATH)
        .env("TERM", "dumb")
        .stdin(std::process::Stdio::null())
        .output()
        .expect("run");
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(
        err.contains("ToolDependencyUnavailable") && err.contains("ripgrep"),
        "{err}"
    );
    assert!(provider.bodies().is_empty());
}

fn grep_with_an_old_rg_on_path(with_cli: bool) -> String {
    let (_layout, program) = bin_layout_with(true, with_cli);
    let old = tempfile::tempdir().expect("old rg");
    runnable::script(
        &old.path().join("rg"),
        "echo 'old-rg-was-used' >&2\nexit 2\n",
    );
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let workspace = dir.path().canonicalize().expect("canonical");
    std::fs::write(workspace.join("hay.txt"), "needle-in-hay\n").expect("hay");
    let provider = MockProvider::start(vec![
        Step::Tool(
            "Grep".into(),
            json!({"pattern": "needle-in-hay", "path": workspace.display().to_string()}),
        ),
        Step::Text("找完了。".into()),
    ]);
    let mut spec = kernel_spawn(&provider, state.path(), None);
    spec.program = &program;
    spec.env = vec![
        (MARKS_ENV.to_string(), "1".to_string()),
        (
            "PATH".to_string(),
            format!("{}:{}", old.path().display(), kernel_support::SYSTEM_PATH),
        ),
    ];
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    s.send_slowly(&[b"g", b"o"]);
    s.wait_for("draft", |s| s.draft_lines().concat() == "go");
    s.send(ENTER);
    s.wait_for("final answer", |s| screen_has(s, "⏺ 找完了。"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    quit(&mut s);
    provider.bodies()[1]["messages"].to_string()
}

#[test]
fn installed_beside_metacodes_the_bundled_rg_beats_an_old_one_on_path() {
    let sent = grep_with_an_old_rg_on_path(true);
    assert!(sent.contains("hay.txt"), "{sent}");
    assert!(!sent.contains("old-rg-was-used"), "{sent}");
}

#[test]
fn a_development_build_takes_the_rg_on_path_first() {
    let sent = grep_with_an_old_rg_on_path(false);
    assert!(!sent.contains("hay.txt"), "{sent}");
}

#[test]
fn two_state_dirs_share_saved_sessions_via_sessions_dir() {
    if !metacodes_tui::kernel::real::SUPPORTS_SESSIONS_DIR {
        return;
    }
    let dir = tempfile::tempdir().expect("workspace");
    let state_a = tempfile::tempdir().expect("state_a");
    let state_b = tempfile::tempdir().expect("state_b");
    let sessions = tempfile::tempdir().expect("sessions");
    let provider = MockProvider::start(vec![
        Step::Text("第一家保存了".into()),
        Step::Text("第二家接上了".into()),
    ]);

    let mut spec_a = kernel_spawn(&provider, state_a.path(), None);
    spec_a.args.push("--sessions-dir".to_string());
    spec_a.args.push(sessions.path().display().to_string());
    let mut s = Session::start(spec_a, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    s.send_slowly(&[b"h", b"i"]);
    s.wait_for("draft", |s| s.draft_lines().concat() == "hi");
    s.send(ENTER);
    s.wait_for("answer a", |s| screen_has(s, "⏺ 第一家保存了"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    let dir = std::mem::replace(&mut s.dir, tempfile::tempdir().expect("swap"));
    quit(&mut s);
    drop(s);

    let project = std::fs::read_dir(sessions.path().join("projects"))
        .expect("sessions projects dir")
        .flatten()
        .next()
        .expect("one shared project")
        .path();
    let session_id = std::fs::read_dir(&project)
        .expect("shared sessions")
        .flatten()
        .find(|e| e.path().join("transcript.jsonl").is_file())
        .expect("saved session in sessions_dir")
        .file_name()
        .to_string_lossy()
        .into_owned();
    let state_a_has_transcript = std::fs::read_dir(state_a.path().join("projects"))
        .into_iter()
        .flatten()
        .flatten()
        .any(|p| {
            p.path()
                .join(&session_id)
                .join("transcript.jsonl")
                .is_file()
        });
    assert!(!state_a_has_transcript);

    let mut spec_b = kernel_spawn(&provider, state_b.path(), Some(&session_id));
    spec_b.args.push("--sessions-dir".to_string());
    spec_b.args.push(sessions.path().display().to_string());
    let mut s = Session::start(spec_b, dir);
    s.wait_for("resumed frame", |s| s.status().contains("input"));
    assert!(screen_has(&s, "❯ hi"), "{}", s.dump());
    assert!(screen_has(&s, "⏺ 第一家保存了"), "{}", s.dump());
    s.send_slowly(&[b"g", b"o"]);
    s.wait_for("draft b", |s| s.draft_lines().concat() == "go");
    s.send(ENTER);
    s.wait_for("answer b", |s| screen_has(s, "⏺ 第二家接上了"));
    s.wait_for("run ended b", |s| s.status().contains("input"));
    quit(&mut s);

    let state_b_has_transcript = std::fs::read_dir(state_b.path().join("projects"))
        .into_iter()
        .flatten()
        .flatten()
        .any(|p| {
            p.path()
                .join(&session_id)
                .join("transcript.jsonl")
                .is_file()
        });
    assert!(!state_b_has_transcript);
}

const STORED_PASSWORD: &str = "pw-4711-SECRET";
const HIDDEN_NOTE: &str = "Output hidden: this command read a stored password.";

fn files_containing(root: &std::path::Path, needle: &str) -> Vec<std::path::PathBuf> {
    let mut found = Vec::new();
    let mut pending = vec![root.to_path_buf()];
    while let Some(dir) = pending.pop() {
        for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.is_dir() {
                pending.push(path);
            } else if std::fs::read(&path)
                .map(|bytes| find(&bytes, needle.as_bytes()).is_some())
                .unwrap_or(false)
            {
                found.push(path);
            }
        }
    }
    found
}

fn files_named(root: &std::path::Path, name: &str) -> Vec<std::path::PathBuf> {
    let mut found = Vec::new();
    let mut pending = vec![root.to_path_buf()];
    while let Some(dir) = pending.pop() {
        for entry in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.is_dir() {
                pending.push(path);
            } else if path.file_name().is_some_and(|n| n == name) {
                found.push(path);
            }
        }
    }
    found
}

#[test]
#[cfg(unix)]
fn a_stored_password_never_reaches_the_output_transcript_hooks_file_changes_or_a_resumed_replay() {
    use std::io::Write;
    use std::os::unix::fs::PermissionsExt;
    let state = tempfile::tempdir().expect("state");
    let home = tempfile::tempdir().expect("home");
    let work = tempfile::tempdir().expect("workspace");
    let workspace = work.path().canonicalize().expect("canonical");
    let home_path = home.path().canonicalize().expect("canonical home");
    let bin = home_path.join("bin");
    std::fs::create_dir_all(&bin).expect("bin");
    let security = bin.join("security");
    std::fs::write(
        &security,
        format!("#!/bin/sh\nprintf '{STORED_PASSWORD}\\n'\n"),
    )
    .expect("fake security");
    std::fs::set_permissions(&security, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    let payloads = home_path.join("hook-payloads.jsonl");
    std::fs::create_dir_all(home_path.join(".claude")).expect(".claude");
    let hook = json!({"type": "command", "command": format!("cat >> '{}'", payloads.display())});
    std::fs::write(
        home_path.join(".claude").join("settings.json"),
        json!({"hooks": {
            "PreToolUse": [{"matcher": "Bash", "hooks": [hook.clone()]}],
            "PostToolUse": [{"matcher": "Bash", "hooks": [hook]}],
        }})
        .to_string(),
    )
    .expect("settings");
    let answers = home_path.join("answers");
    std::fs::write(&answers, "y\n").expect("answers");
    let target = workspace.join("pw.txt");
    let provider = MockProvider::start(vec![
        Step::Tools(vec![
            (
                "Bash".into(),
                json!({"command": "security find-generic-password -s example -w"}),
            ),
            (
                "Bash".into(),
                json!({"command": format!("security find-generic-password -s example -w > {}", target.display())}),
            ),
        ]),
        Step::Text("credential run finished".into()),
    ]);
    let search_path = format!("{}:{}", bin.display(), kernel_support::SYSTEM_PATH);
    let mut child = std::process::Command::new(BIN)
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
            "--permission",
            "bypassPermissions",
        ])
        .env_clear()
        .env("HOME", &home_path)
        .env("TERM", "dumb")
        .envs(kernel_support::bundle_tools_env())
        .env("PATH", &search_path)
        .env("OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT", "true")
        .env("METACODES_ANSWERS", &answers)
        .current_dir(&workspace)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("spawn");
    child
        .stdin
        .take()
        .expect("stdin")
        .write_all(b"read the password\n")
        .expect("write");
    let out = child.wait_with_output().expect("run");
    let shown = format!(
        "{}{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(out.status.success(), "{shown}");
    assert!(shown.contains("credential run finished"), "{shown}");
    assert!(
        shown.contains("[Permission] Bash: queued answer 'y' -> allowed"),
        "{shown}"
    );
    assert!(!shown.contains(STORED_PASSWORD), "{shown}");

    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 2, "{shown}");
    let followup = bodies[1].to_string();
    assert_eq!(
        count(followup.as_bytes(), HIDDEN_NOTE.as_bytes()),
        2,
        "{followup}"
    );
    assert!(!followup.contains(STORED_PASSWORD), "{followup}");
    assert!(
        std::fs::read_to_string(&target)
            .expect("the approved write ran")
            .contains(STORED_PASSWORD)
    );

    let hooks = std::fs::read_to_string(&payloads).expect("the hooks ran");
    assert!(
        hooks.contains("PreToolUse") && hooks.contains("PostToolUse"),
        "{hooks}"
    );
    assert!(hooks.contains(HIDDEN_NOTE), "{hooks}");
    assert!(!hooks.contains(STORED_PASSWORD), "{hooks}");

    let transcripts = files_named(state.path(), "transcript.jsonl");
    assert_eq!(transcripts.len(), 1, "{transcripts:?}");
    assert!(
        std::fs::read_to_string(&transcripts[0])
            .unwrap()
            .contains(HIDDEN_NOTE)
    );
    let leaked = files_containing(state.path(), STORED_PASSWORD);
    assert!(leaked.is_empty(), "the password reached {leaked:?}");
    let session_id = transcripts[0]
        .parent()
        .and_then(|p| p.file_name())
        .expect("session dir")
        .to_string_lossy()
        .into_owned();

    let mut dumb = kernel_spawn(&provider, state.path(), Some(&session_id));
    dumb.env.push(("TERM".into(), "dumb".into()));
    dumb.env
        .push(("HOME".into(), home_path.display().to_string()));
    let mut s = Session::start(dumb, work);
    s.wait_for("line prompt", |s| s.lines().iter().any(|l| l == ">"));
    assert!(screen_has(&s, "credential run finished"), "{}", s.dump());
    s.send(b"/exit\r");
    s.wait_for("goodbye", |s| s.lines().iter().any(|l| l == "Goodbye!"));
    assert_eq!(s.wait_exit(), 0);
    assert_eq!(s.count(STORED_PASSWORD.as_bytes()), 0, "{}", s.dump());
    let work = std::mem::replace(&mut s.dir, tempfile::tempdir().expect("swap"));
    drop(s);

    let mut full = kernel_spawn(&provider, state.path(), Some(&session_id));
    full.env
        .push(("HOME".into(), home_path.display().to_string()));
    let mut s = Session::start(full, work);
    s.wait_for("resumed frame", |s| s.status().contains("input"));
    assert!(screen_has(&s, "credential run finished"), "{}", s.dump());
    quit(&mut s);
    assert_eq!(s.count(STORED_PASSWORD.as_bytes()), 0, "{}", s.dump());
    assert_eq!(provider.bodies().len(), 2);
    assert!(files_containing(state.path(), STORED_PASSWORD).is_empty());
}

#[test]
#[cfg(unix)]
fn the_full_screen_never_shows_the_password_while_the_read_runs() {
    use std::os::unix::fs::PermissionsExt;
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let bin = dir.path().canonicalize().expect("canonical").join("bin");
    std::fs::create_dir_all(&bin).expect("bin");
    let security = bin.join("security");
    std::fs::write(
        &security,
        format!("#!/bin/sh\nprintf '{STORED_PASSWORD}\\n'\n"),
    )
    .expect("fake security");
    std::fs::set_permissions(&security, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    let provider = MockProvider::start(vec![
        Step::Tool(
            "Bash".into(),
            json!({"command": format!("{} find-generic-password -s example -w", security.display())}),
        ),
        Step::Text("read finished".into()),
    ]);
    let mut spec = kernel_spawn(&provider, state.path(), None);
    let mode = spec
        .args
        .iter()
        .position(|a| a == "default")
        .expect("permission");
    spec.args[mode] = "bypassPermissions".into();
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    type_line(&mut s, "go");
    s.wait_for("answer", |s| screen_has(s, "⏺ read finished"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    assert!(screen_has(&s, "⏺ Ran 1 shell command"), "{}", s.dump());
    quit(&mut s);
    assert_eq!(s.count(STORED_PASSWORD.as_bytes()), 0, "{}", s.dump());
    let followup = provider.bodies()[1].to_string();
    assert!(followup.contains(HIDDEN_NOTE), "{followup}");
    assert!(!followup.contains(STORED_PASSWORD), "{followup}");
}
