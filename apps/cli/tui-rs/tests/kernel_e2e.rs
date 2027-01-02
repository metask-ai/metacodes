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
        program: common::bin(),
        args,
        cols: 80,
        rows: 24,
        answers: Default::default(),
        env: std::iter::once((MARKS_ENV.to_string(), "1".to_string()))
            .chain(kernel_support::bundle_tools_env())
            .collect(),
    }
}

fn wait_resumed(s: &mut Session) {
    s.wait_for("the resumed session takes input", |s| {
        screen_has(s, "Resumed session (") && screen_has(s, PLACEHOLDER)
    });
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
    assert!(
        !s.screen().alternate_screen(),
        "still on the alternate screen"
    );
}

#[test]
#[cfg_attr(
    windows,
    ignore = "#1784: under ConPTY the frame mark arrives before the screen it marks"
)]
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
    assert!(!boxed_text(&s.lines()).contains("Actual"), "{}", s.dump());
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
    let hint_line = main_screen
        .lines()
        .find(|line| line.contains("--resume"))
        .expect("resume hint line");
    let target = if metacodes_tui::kernel::real::ABI_REVISION < 37 {
        ""
    } else if cfg!(windows) {
        " \"hi\""
    } else {
        " 'hi'"
    };
    assert!(
        main_screen.contains("metacodes --state-dir ")
            && hint_line
                .trim_end()
                .ends_with(&format!(" --resume{target}")),
        "{main_screen}"
    );
    assert!(
        !hint_line
            .split_whitespace()
            .any(|tok| tok.len() == 24 && tok.bytes().all(|b| b.is_ascii_hexdigit())),
        "resume hint must not expose 24-hex session id: {hint_line}"
    );
    assert_eq!(provider.bodies().len(), 3);
}

#[cfg(unix)]
#[test]
fn the_permission_box_names_the_file_a_write_through_a_link_really_reaches() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let outside_dir = tempfile::tempdir().expect("outside");
    let workspace = dir.path().canonicalize().expect("canonical");
    let outside = outside_dir.path().canonicalize().expect("canonical");
    let victim = outside.join("victim.txt");
    std::fs::write(&victim, "outside the workspace\n").expect("victim");
    let real_in = workspace.join("real-in.txt");
    std::fs::write(&real_in, "inside\n").expect("real-in");
    let link_out = workspace.join("link-out.txt");
    let link_in = workspace.join("link-in.txt");
    std::os::unix::fs::symlink(&victim, &link_out).expect("link out");
    std::os::unix::fs::symlink(&real_in, &link_in).expect("link in");
    let plain = workspace.join("plain.txt");
    let write = |path: &std::path::Path| {
        Step::Tool(
            "Write".into(),
            json!({"file_path": path.display().to_string(), "content": "new\n"}),
        )
    };
    let provider = MockProvider::start(vec![
        write(&link_out),
        write(&link_in),
        write(&plain),
        Step::Text("三次都问过了。".into()),
    ]);
    let squeeze = |text: &str| -> String { text.chars().filter(|c| !c.is_whitespace()).collect() };
    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    s.send_slowly(&[b"g", b"o"]);
    s.wait_for("draft", |s| s.draft_lines().concat() == "go");
    s.send(ENTER);

    let mut boxes = Vec::new();
    for (i, name) in ["link-out.txt", "link-in.txt", "plain.txt"]
        .into_iter()
        .enumerate()
    {
        s.wait_for(name, |s| {
            s.status().contains("dialog") && squeeze(&boxed_text(&s.lines())).contains(name)
        });
        boxes.push(squeeze(&boxed_text(&s.lines())));
        s.send(b"\x1b");
        let declined = i + 1;
        s.wait_to_show("declined write", declined, |s| {
            s.lines()
                .iter()
                .filter(|line| line.contains("user declined 'Write' via prompt"))
                .count()
        });
    }
    s.wait_for("final answer", |s| screen_has(s, "⏺ 三次都问过了。"));
    s.wait_for("run ended", |s| s.status().contains("input"));

    let outside_line = squeeze(&format!(
        "Actual file (outside the workspace): {}",
        victim.display()
    ));
    assert!(boxes[0].contains(&outside_line), "{}", boxes[0]);
    assert!(
        boxes[1].contains(&squeeze(&format!("Actual file: {}", real_in.display()))),
        "{}",
        boxes[1]
    );
    assert!(!boxes[1].contains("outsidetheworkspace"), "{}", boxes[1]);
    assert!(!boxes[2].contains("Actualfile"), "{}", boxes[2]);
    assert_eq!(
        std::fs::read_to_string(&victim).expect("victim"),
        "outside the workspace\n"
    );
    assert_eq!(
        std::fs::read_to_string(&real_in).expect("real-in"),
        "inside\n"
    );
    assert!(!plain.exists());
    quit(&mut s);
}

#[test]
#[cfg_attr(
    windows,
    ignore = "#1784: under ConPTY the resumed first frame is not on the screen when its mark arrives"
)]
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
    wait_resumed(&mut s);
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
#[cfg_attr(
    windows,
    ignore = "#1784: under ConPTY the task panel layout check reads a screen that is not redrawn yet"
)]
fn model_task_tools_fill_the_task_panel_above_the_input_box() {
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![
        Step::Tool(
            "TaskCreate".into(),
            json!({"subject": "build the widget", "description": "d", "activeForm": "Building the widget"}),
        ),
        Step::Tool(
            "TaskUpdate".into(),
            json!({"taskId": "1", "status": "in_progress"}),
        ),
        Step::Text("started".into()),
    ]);
    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    assert!(!screen_has(&s, "◼"), "{}", s.dump());
    type_line(&mut s, "make a task");
    s.wait_for("answer", |s| screen_has(s, "⏺ started"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    assert!(!screen_has(&s, "Permission required"), "{}", s.dump());
    s.wait_for("the task row above the box", |s| {
        let (top, _) = s.input_rows();
        s.lines()[..top.saturating_sub(1)]
            .iter()
            .rfind(|l| !l.is_empty())
            .is_some_and(|row| row.trim() == "◼ Building the widget")
    });
    let (top, bottom) = s.input_rows();
    assert_eq!(bottom - top, 1, "{}", s.dump());
    assert!(
        s.lines()[bottom + 1].contains("? for shortcuts"),
        "{}",
        s.dump()
    );
    quit(&mut s);
    assert_eq!(provider.bodies().len(), 3);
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
    let state = tempfile::tempdir().expect("state");
    let home = tempfile::tempdir().expect("home");
    let work = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![Step::Text("piped reply".into())]);
    let mut child = std::process::Command::new(common::bin())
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
    write_stdin(&mut child, b"hi\n");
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
    let program = bin.join(kernel_support::exe("metacodes-tui"));
    runnable::copy(std::path::Path::new(common::bin()), &program);
    let bundle = kernel_support::bundle_bin();
    let mut tools = vec!["metacodes-fs-helper"];
    if with_rg {
        tools.push("rg");
    }
    for tool in tools {
        let name = kernel_support::exe(tool);
        let source = bundle.join(&name);
        if tool == "metacodes-fs-helper" && !source.is_file() {
            continue;
        }
        runnable::copy(&source, &bin.join(&name));
    }
    if with_cli {
        #[cfg(unix)]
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

#[cfg(unix)]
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
            kernel_support::search_path_with(old.path()),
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

#[cfg(unix)]
#[test]
fn installed_beside_metacodes_the_bundled_rg_beats_an_old_one_on_path() {
    let sent = grep_with_an_old_rg_on_path(true);
    assert!(sent.contains("hay.txt"), "{sent}");
    assert!(!sent.contains("old-rg-was-used"), "{sent}");
}

#[cfg(unix)]
#[test]
fn a_development_build_takes_the_rg_on_path_first() {
    let sent = grep_with_an_old_rg_on_path(false);
    assert!(!sent.contains("hay.txt"), "{sent}");
}

#[test]
#[cfg_attr(
    windows,
    ignore = "#1784: under ConPTY the resumed first frame is not on the screen when its mark arrives"
)]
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
    wait_resumed(&mut s);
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

    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 2);
    let texts = kernel_support::user_texts(&bodies[1]);
    let hi = texts.iter().position(|t| t.trim() == "hi");
    let saved = texts.iter().position(|t| t.contains("第一家保存了"));
    let go = texts.iter().position(|t| t.trim() == "go");
    assert!(
        matches!((hi, saved, go), (Some(h), Some(a), Some(g)) if h < a && a < g),
        "{texts:#?}"
    );
}

#[cfg(unix)]
const STORED_PASSWORD: &str = "pw-4711-SECRET";
#[cfg(unix)]
const HIDDEN_NOTE: &str = "Output hidden: this command read a stored password.";

#[cfg(unix)]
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
    if kernel_support::skip_below_abi_revision(36) {
        return;
    }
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
    let mut child = std::process::Command::new(common::bin())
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
    write_stdin(&mut child, b"read the password\n");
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
    wait_resumed(&mut s);
    assert!(screen_has(&s, "credential run finished"), "{}", s.dump());
    quit(&mut s);
    assert_eq!(s.count(STORED_PASSWORD.as_bytes()), 0, "{}", s.dump());
    assert_eq!(provider.bodies().len(), 2);
    assert!(files_containing(state.path(), STORED_PASSWORD).is_empty());
}

#[test]
#[cfg(unix)]
fn the_full_screen_never_shows_the_password_while_the_read_runs() {
    if kernel_support::skip_below_abi_revision(36) {
        return;
    }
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

const SLOW_SERVER: &str = r#"#!/bin/sh
sleep 8
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
  case "$line" in
    *'"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"slow","version":"1"}}}\n' "$id" ;;
    *'"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo_slow_4k","description":"echoes","inputSchema":{"type":"object","properties":{}}}]}}\n' "$id" ;;
    *) if [ -n "$id" ]; then printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id"; fi ;;
  esac
done
"#;

fn slow_mcp_session(provider: &MockProvider) -> (Session, tempfile::TempDir) {
    let state = tempfile::tempdir().expect("state");
    let script = state.path().join("slow-server.sh");
    std::fs::write(&script, SLOW_SERVER).unwrap();
    let (command, args) = kernel_support::sh_command(&[script.display().to_string()]);
    let config = json!({"mcpServers": {"slow": {
        "command": command,
        "args": args,
    }}});
    std::fs::write(state.path().join("config.json"), config.to_string()).unwrap();
    let dir = tempfile::tempdir().expect("workspace");
    let started = std::time::Instant::now();
    let mut s = Session::start(kernel_spawn(provider, state.path(), None), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    s.wait_for("the footer names the connecting server", |s| {
        s.footer().contains("connecting to MCP servers (0/1)")
    });
    s.send(b"hi");
    s.wait_for("typing before the server answers", |s| {
        s.draft_lines().concat() == "hi"
    });
    assert!(
        started.elapsed() < std::time::Duration::from_secs(5),
        "{:?}",
        started.elapsed()
    );
    (s, state)
}

fn send_and_wait_for_the_server(s: &mut Session) {
    s.send(ENTER);
    s.wait_for("the wait for the server", |s| {
        screen_has(s, "Connecting to MCP servers")
    });
    assert!(s.status().contains("generating"), "{}", s.status());
}

#[test]
#[cfg_attr(
    windows,
    ignore = "#1784: under ConPTY the screen still shows the connecting notice after Escape"
)]
fn slow_mcp_does_not_block_the_prompt_and_abort_cleanly() {
    let provider = MockProvider::start(vec![Step::Text("answered after the server".into())]);
    let (mut s, _state) = slow_mcp_session(&provider);
    send_and_wait_for_the_server(&mut s);
    assert!(
        s.try_wait_for(std::time::Duration::from_secs(15), |s| {
            screen_has(s, "⏺ answered after the server")
        }),
        "{}",
        s.dump()
    );
    s.wait_for("back to input", |s| s.status().contains("input"));
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 1);
    assert!(
        bodies[0].to_string().contains("mcp__slow__echo_slow_4k"),
        "{}",
        bodies[0]
    );
    quit(&mut s);

    let provider = MockProvider::start(vec![Step::Text("never asked".into())]);
    let (mut s, _state) = slow_mcp_session(&provider);
    send_and_wait_for_the_server(&mut s);
    s.send(b"\x1b");
    s.wait_for("back to input", |s| s.status().contains("input"));
    assert!(!screen_has(&s, "Connecting to MCP servers"), "{}", s.dump());
    s.send(b"again");
    s.wait_for("typing after the cancel", |s| {
        s.draft_lines().concat() == "again"
    });
    s.settle(std::time::Duration::from_millis(8500));
    assert!(provider.bodies().is_empty(), "{:?}", provider.bodies());
    s.send(CTRL_C);
    s.wait_for("draft cleared", |s| s.draft_lines().concat().is_empty());
    s.wait_for("exit hint cleared", |s| {
        !s.footer().contains("Press Ctrl-C again to exit")
    });
    quit(&mut s);

    let (mut s, _state) = slow_mcp_session(&provider);
    assert!(
        s.footer().contains("connecting to MCP servers (0/1)"),
        "{}",
        s.dump()
    );
    s.send(CTRL_C);
    s.wait_for("draft cleared", |s| s.draft_lines().concat().is_empty());
    s.wait_for("exit hint cleared", |s| {
        !s.footer().contains("Press Ctrl-C again to exit")
    });
    let sent = std::time::Instant::now();
    quit(&mut s);
    assert!(
        sent.elapsed() < std::time::Duration::from_secs(3),
        "{:?}",
        sent.elapsed()
    );
    assert!(provider.bodies().is_empty());
}

#[cfg(unix)]
fn session_dir(state: &std::path::Path) -> std::path::PathBuf {
    let project = std::fs::read_dir(state.join("projects"))
        .expect("projects dir")
        .flatten()
        .next()
        .expect("one project")
        .path();
    std::fs::read_dir(&project)
        .expect("sessions")
        .flatten()
        .map(|e| e.path())
        .find(|p| p.join("tool-observations.jsonl").is_file())
        .expect("a session with a journal")
}

#[cfg(unix)]
fn journal_kinds(session: &std::path::Path) -> Vec<serde_json::Value> {
    std::fs::read_to_string(session.join("tool-observations.jsonl"))
        .unwrap()
        .lines()
        .map(|l| serde_json::from_str::<serde_json::Value>(l).unwrap()["event"].clone())
        .collect()
}

#[cfg(unix)]
fn kind(event: &serde_json::Value) -> String {
    event.as_object().unwrap().keys().next().unwrap().clone()
}

#[cfg(unix)]
fn signalled_mid_run(
    signal: libc::c_int,
    name: &str,
) -> (tempfile::TempDir, tempfile::TempDir, String) {
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![
        Step::Text("seeded".into()),
        Step::Stall("counting".into()),
    ]);
    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    type_line(&mut s, "seed");
    s.wait_for("answer", |s| screen_has(s, "⏺ seeded"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    type_line(&mut s, "count slowly");
    s.wait_for("partial", |s| screen_has(s, "counting"));
    let session = session_dir(state.path());
    assert!(session.join("tool-observations.lock").exists());
    let pid = s.pid().expect("pid") as libc::pid_t;
    unsafe {
        libc::kill(pid, signal);
    }
    let (_, died_of) = s.wait_end();
    let workspace = std::mem::replace(&mut s.dir, tempfile::tempdir().expect("swap"));
    assert!(died_of.unwrap_or_default().contains(name), "{}", s.dump());
    assert!(!s.screen().alternate_screen(), "{}", s.dump());
    let screen = s.lines().join("\n");
    assert_eq!(
        screen.contains("Resume this session with:"),
        signal != libc::SIGHUP,
        "{screen}"
    );
    if signal != libc::SIGHUP {
        let hint_line = screen
            .lines()
            .find(|line| line.contains("--resume"))
            .expect("resume hint line");
        assert!(
            !hint_line
                .split_whitespace()
                .any(|tok| tok.len() == 24 && tok.bytes().all(|b| b.is_ascii_hexdigit())),
            "resume hint must not expose 24-hex session id: {hint_line}"
        );
    }
    let events = journal_kinds(&session);
    let kinds: Vec<String> = events.iter().map(kind).collect();
    assert_eq!(
        kinds.iter().filter(|k| *k == "run_started").count(),
        2,
        "{kinds:?}"
    );
    assert_eq!(kinds.last().map(String::as_str), Some("run_finished"));
    let stop = &events.last().unwrap()["run_finished"]["stop_reason"];
    assert_ne!(stop, "end_turn", "{stop}");
    assert!(
        !session.join("tool-observations.lock").exists(),
        "a closed Run gives its lease up"
    );
    let id = session.file_name().unwrap().to_string_lossy().into_owned();
    (state, workspace, id)
}

#[cfg(unix)]
fn resume_and_answer(
    state: &std::path::Path,
    dir: tempfile::TempDir,
    id: &str,
    provider: &MockProvider,
    then: impl FnOnce(&mut Session),
) {
    let mut s = Session::start(kernel_spawn(provider, state, Some(id)), dir);
    wait_resumed(&mut s);
    type_line(&mut s, "continue");
    then(&mut s);
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn sigterm_or_sighup_mid_run_closes_the_journal_and_the_resume_is_not_abandoned() {
    for (signal, name) in [(libc::SIGTERM, "Terminated"), (libc::SIGHUP, "Hangup")] {
        let (state, workspace, id) = signalled_mid_run(signal, name);
        let provider = MockProvider::start(vec![Step::Text("resumed reply".into())]);
        resume_and_answer(state.path(), workspace, &id, &provider, |s| {
            s.wait_for("the resumed answer", |s| screen_has(s, "⏺ resumed reply"));
            s.wait_for("run ended", |s| s.status().contains("input"));
            assert!(!screen_has(s, "abandoned"), "{}", s.dump());
        });
        let kinds: Vec<String> = journal_kinds(&session_dir(state.path()))
            .iter()
            .map(kind)
            .collect();
        assert!(!kinds.iter().any(|k| k == "run_abandoned"), "{kinds:?}");
        assert_eq!(kinds.last().map(String::as_str), Some("run_finished"));
    }
}

#[cfg(unix)]
#[test]
fn a_held_run_lease_refuses_the_turn_with_the_holder_pid_and_the_tui_stays_up() {
    use std::io::Write;
    use std::os::fd::AsRawFd;
    let (state, workspace, id) = signalled_mid_run(libc::SIGTERM, "Terminated");
    let session = session_dir(state.path());
    let owner = std::process::id();
    let record = json!({
        "schema_version": "metacodes-run-lease-v1",
        "pid": owner,
        "run_id": "0123456789abcdef01234567",
        "acquired_wall_ns": 1793020790000000000u64,
        "state": "running",
    });
    let mut lease = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(true)
        .open(session.join("tool-observations.lock"))
        .unwrap();
    lease.write_all(record.to_string().as_bytes()).unwrap();
    assert_eq!(
        unsafe { libc::flock(lease.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) },
        0
    );
    let provider = MockProvider::start(vec![Step::Text("should not reach".into())]);
    resume_and_answer(state.path(), workspace, &id, &provider, |s| {
        let pid = format!("pid {owner}");
        s.wait_for("the refusal naming the holder", |s| {
            s.lines().join(" ").contains(&pid)
        });
        s.wait_for("back to input", |s| s.status().contains("input"));
        s.send(b"x");
        s.wait_for("typing still works", |s| s.draft_lines().concat() == "x");
        s.send(CTRL_C);
        s.wait_for("draft cleared", |s| s.draft_lines().concat().is_empty());
        s.wait_for("exit hint cleared", |s| {
            !s.footer().contains("Press Ctrl-C again to exit")
        });
    });
    assert!(provider.bodies().is_empty());
    drop(lease);
}

#[cfg(unix)]
fn open_skills(s: &mut Session) {
    type_line(s, "/skills");
    s.wait_for("the skills dialog", |s| {
        screen_has(
            s,
            "0 skills · enter/space to cycle, / to search, Esc to close",
        )
    });
}

#[cfg(unix)]
fn open_login(s: &mut Session) {
    type_line(s, "/login chatgpt-codex");
    s.wait_for("the sign-in waiting for the browser", |s| {
        screen_has(s, "Signing in to ChatGPT (Codex)") && screen_has(s, "Address: (paste it here)")
    });
}

#[cfg(unix)]
#[test]
fn sigterm_and_sighup_while_skills_or_a_browser_sign_in_is_open_restore_the_terminal() {
    for open in [open_skills as fn(&mut Session), open_login] {
        for (signal, name) in [(libc::SIGTERM, "Terminated"), (libc::SIGHUP, "Hangup")] {
            let state = tempfile::tempdir().expect("state");
            let dir = tempfile::tempdir().expect("workspace");
            let provider = MockProvider::start(Vec::new());
            let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
            s.wait_for("first frame", |s| s.status().contains("input"));
            open(&mut s);
            let pid = s.pid().expect("pid") as libc::pid_t;
            let sent = std::time::Instant::now();
            unsafe {
                libc::kill(pid, signal);
            }
            let (_, died_of) = s.wait_end();
            assert!(
                sent.elapsed() < std::time::Duration::from_secs(4),
                "{:?}",
                sent.elapsed()
            );
            assert!(died_of.unwrap_or_default().contains(name), "{}", s.dump());
            assert!(!s.screen().alternate_screen(), "{}", s.dump());
            assert_eq!(
                s.count(b"\x1b[?1049l"),
                s.count(b"\x1b[?1049h"),
                "left the screen"
            );
            assert!(s.count(b"\x1b[?2004l") >= 1, "bracketed paste off");
        }
    }
}

fn transcripts_on_disk(state: &std::path::Path) -> usize {
    let Ok(projects) = std::fs::read_dir(state.join("projects")) else {
        return 0;
    };
    projects
        .flatten()
        .filter_map(|p| std::fs::read_dir(p.path()).ok())
        .flat_map(|sessions| sessions.flatten())
        .filter(|s| s.path().join("transcript.jsonl").is_file())
        .count()
}

#[test]
fn no_resume_hint_for_a_session_without_a_transcript() {
    const HINT: &str = "Resume this session with:";
    let state = tempfile::tempdir().expect("state");
    let provider = MockProvider::start(vec![Step::Text("PELICAN_ACK".into())]);

    let dir = tempfile::tempdir().expect("workspace");
    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    quit(&mut s);
    assert_eq!(s.count(HINT.as_bytes()), 0, "{}", s.dump());
    assert_eq!(transcripts_on_disk(state.path()), 0);
    let dir = std::mem::replace(&mut s.dir, tempfile::tempdir().expect("swap"));
    drop(s);

    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    type_line(&mut s, "remember the word PELICAN");
    s.wait_for("answer", |s| screen_has(s, "⏺ PELICAN_ACK"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    type_line(&mut s, "/clear");
    s.wait_for("cleared", |s| !screen_has(s, "⏺ PELICAN_ACK"));
    s.wait_for("input", |s| s.status().contains("input"));
    type_line(&mut s, "/exit");
    s.wait_for("goodbye", |s| screen_has(s, "Goodbye!"));
    assert_eq!(s.wait_exit(), 0);
    assert_eq!(s.count(HINT.as_bytes()), 0, "{}", s.dump());
    assert_eq!(transcripts_on_disk(state.path()), 1);
    assert_eq!(provider.bodies().len(), 1);
}

const COMPACT_TURNS: usize = 6;

fn compactable_steps(summary: Step) -> Vec<Step> {
    let mut steps: Vec<Step> = (0..COMPACT_TURNS)
        .map(|i| Step::Text(format!("ANSWER-{i}")))
        .collect();
    steps[COMPACT_TURNS - 1] = Step::Usage(120_000, format!("ANSWER-{}", COMPACT_TURNS - 1));
    steps.push(summary);
    steps
}

fn converse_until_compactable(s: &mut Session) {
    s.wait_for("first frame", |s| s.status().contains("input"));
    let long = (0..120)
        .map(|i| format!("line {i} of an early message that is long enough to be worth compacting"))
        .collect::<Vec<_>>()
        .join("\n");
    s.send(b"\x1b[200~");
    s.send(long.as_bytes());
    s.send(b"\x1b[201~");
    s.wait_for("pasted", |s| {
        s.draft_lines().concat().contains("[Pasted text")
    });
    s.send(ENTER);
    s.wait_for("first answer", |s| screen_has(s, "⏺ ANSWER-0"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    for i in 1..COMPACT_TURNS {
        type_line(s, &format!("q{i}"));
        let answer = format!("⏺ ANSWER-{i}");
        s.wait_for("answer", move |s| screen_has(s, &answer));
        s.wait_for("run ended", |s| s.status().contains("input"));
    }
    assert!(s.footer().contains("? for shortcuts"), "{}", s.dump());
}

fn keeps_the_whole_conversation(body: &serde_json::Value) -> bool {
    let text = body.to_string();
    text.contains("line 0 of an early message")
        && (0..COMPACT_TURNS).all(|i| text.contains(&format!("ANSWER-{i}")))
}

#[test]
#[cfg_attr(
    windows,
    ignore = "#1783: the bracketed paste this test writes is not a paste in the Windows console"
)]
fn a_mode_chosen_during_compact_is_in_force_once_it_ends() {
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let gate = kernel_support::Gate::new();
    let mut steps = compactable_steps(Step::Gated(
        gate.clone(),
        Box::new(Step::Text("SUMMARY".into())),
    ));
    steps.push(Step::Text("AFTER-COMPACT".into()));
    let provider = MockProvider::start(steps);
    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    converse_until_compactable(&mut s);

    type_line(&mut s, "/compact");
    gate.wait_arrived();
    s.wait_for("compacting status", |s| {
        screen_has(s, "Compacting conversation…")
    });
    s.send(b"\x1b[Z");
    s.wait_for("mode waits for the compaction", |s| {
        s.footer().contains("once this turn ends")
    });
    s.send(b"queued");
    s.wait_for("typed while compacting", |s| {
        s.draft_lines().concat() == "queued"
    });
    s.send(ENTER);
    s.wait_for("queued below", |s| screen_has(s, "⏳ queued"));
    assert_eq!(provider.bodies().len(), COMPACT_TURNS + 1);
    gate.open();
    s.wait_for("compacted", |s| screen_has(s, "Compacted the conversation"));
    s.wait_for("queued input sent", |s| screen_has(s, "⏺ AFTER-COMPACT"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    s.wait_for("mode in force", |s| {
        s.footer().contains("accept edits on") && !s.footer().contains("once this turn ends")
    });
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), COMPACT_TURNS + 2);
    let after = bodies.last().unwrap();
    assert!(after.to_string().contains("queued"), "{after}");
    assert!(!keeps_the_whole_conversation(after), "{after}");
    quit(&mut s);
}

#[test]
#[cfg_attr(
    windows,
    ignore = "#1783: the bracketed paste this test writes is not a paste in the Windows console"
)]
fn the_screen_answers_during_compact_and_escape_cancels_it() {
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let gate = kernel_support::Gate::new();
    let mut steps = compactable_steps(Step::Gated(
        gate.clone(),
        Box::new(Step::Text("SUMMARY".into())),
    ));
    steps.push(Step::Text("AFTER-CANCEL".into()));
    let provider = MockProvider::start(steps);
    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    converse_until_compactable(&mut s);

    type_line(&mut s, "/compact");
    gate.wait_arrived();
    s.wait_for("compacting status", |s| {
        screen_has(s, "Compacting conversation…") && s.footer().contains("esc to interrupt")
    });
    s.send(b"queued");
    s.wait_for("typed while compacting", |s| {
        s.draft_lines().concat() == "queued"
    });
    s.send(ENTER);
    s.wait_for("queued below", |s| screen_has(s, "⏳ queued"));
    s.send(b"\x1b");
    s.wait_for("cancelled", |s| {
        screen_has(s, "Compaction cancelled; history was not changed.")
    });
    assert!(!gate.released());
    s.wait_for("queued input sent", |s| screen_has(s, "⏺ AFTER-CANCEL"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    assert!(!screen_has(&s, "Compacting conversation"), "{}", s.dump());
    quit(&mut s);
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), COMPACT_TURNS + 2);
    let after = bodies.last().unwrap();
    assert!(after.to_string().contains("queued"), "{after}");
    assert!(keeps_the_whole_conversation(after), "{after}");
}

fn has_session_id(text: &str) -> bool {
    text.as_bytes().windows(24).any(|w| {
        w.iter()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(b))
    })
}

fn write_stdin(child: &mut std::process::Child, stdin: &[u8]) {
    use std::io::Write;
    let mut input = child.stdin.take().expect("stdin");
    match input.write_all(stdin) {
        Ok(()) => {}
        Err(err) if err.kind() == std::io::ErrorKind::BrokenPipe => {}
        Err(err) => panic!("write: {err}"),
    }
    match input.flush() {
        Ok(()) => {}
        Err(err) if err.kind() == std::io::ErrorKind::BrokenPipe => {}
        Err(err) => panic!("flush: {err}"),
    }
    drop(input);
}

fn piped_run(
    provider: &MockProvider,
    state: &std::path::Path,
    home: &std::path::Path,
    work: &std::path::Path,
    extra: &[&str],
    stdin: &[u8],
) -> std::process::Output {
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
    ];
    args.extend(extra.iter().map(|a| a.to_string()));
    let mut child = std::process::Command::new(common::bin())
        .args(&args)
        .env_clear()
        .env("HOME", home)
        .env("TERM", "xterm-256color")
        .envs(kernel_support::bundle_tools_env())
        .current_dir(work)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("spawn");
    write_stdin(&mut child, stdin);
    child.wait_with_output().expect("run")
}

#[test]
fn a_bare_resume_without_a_terminal_resumes_the_latest_session_and_names_it_without_an_id() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    let state = tempfile::tempdir().expect("state");
    let home = tempfile::tempdir().expect("home");
    let work = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![
        Step::Text("older reply".into()),
        Step::Text("latest reply".into()),
        Step::Text("resumed reply".into()),
        Step::Text("titled reply".into()),
    ]);
    let older = piped_run(
        &provider,
        state.path(),
        home.path(),
        work.path(),
        &[],
        b"older notes\n",
    );
    assert!(older.status.success(), "{older:?}");
    std::thread::sleep(std::time::Duration::from_millis(20));
    let latest = piped_run(
        &provider,
        state.path(),
        home.path(),
        work.path(),
        &[],
        b"fix the build\n",
    );
    assert!(latest.status.success(), "{latest:?}");

    let resumed = piped_run(
        &provider,
        state.path(),
        home.path(),
        work.path(),
        &["--resume"],
        b"and now?\n",
    );
    let stderr = String::from_utf8_lossy(&resumed.stderr);
    let stdout = String::from_utf8_lossy(&resumed.stdout);
    assert!(resumed.status.success(), "{stdout}{stderr}");
    assert!(stderr.contains("Resuming: fix the build\n"), "{stderr}");
    assert!(!has_session_id(&stderr), "{stderr}");
    assert!(!has_session_id(&stdout), "{stdout}");
    assert!(stdout.contains("resumed reply"), "{stdout}");
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 3, "{stdout}{stderr}");
    let texts = kernel_support::user_texts(&bodies[2]);
    assert!(texts.iter().any(|t| t == "fix the build"), "{texts:#?}");
    assert!(!texts.iter().any(|t| t == "older notes"), "{texts:#?}");

    let titled = piped_run(
        &provider,
        state.path(),
        home.path(),
        work.path(),
        &["--resume", "older notes"],
        b"back to it\n",
    );
    let stderr = String::from_utf8_lossy(&titled.stderr);
    assert!(titled.status.success(), "{stderr}");
    assert!(stderr.contains("Resuming: older notes\n"), "{stderr}");
    assert!(!has_session_id(&stderr), "{stderr}");
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 4, "{stderr}");
    let texts = kernel_support::user_texts(&bodies[3]);
    assert!(texts.iter().any(|t| t == "older notes"), "{texts:#?}");
}

#[test]
fn a_bare_resume_without_a_terminal_in_an_empty_directory_fails_without_an_id() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    let state = tempfile::tempdir().expect("state");
    let home = tempfile::tempdir().expect("home");
    let work = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![Step::Text("never".into())]);
    let out = piped_run(
        &provider,
        state.path(),
        home.path(),
        work.path(),
        &["--resume"],
        b"hi\n",
    );
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(1), "{stderr}");
    assert_eq!(
        stderr,
        "error: --resume: no saved sessions in this directory.\n"
    );
    assert!(provider.bodies().is_empty());
}

fn metask_spawn(provider: &MockProvider, state: &std::path::Path) -> Spawn<'static> {
    let mut spec = kernel_spawn(provider, state, None);
    let at = |spec: &Spawn<'static>, flag: &str| {
        spec.args
            .iter()
            .position(|a| a == flag)
            .expect("flag in kernel_spawn")
            + 1
    };
    let provider_at = at(&spec, "--provider");
    spec.args[provider_at] = "metask".to_string();
    let model_at = at(&spec, "--model");
    spec.args[model_at] = "claude-sonnet-4-6".to_string();
    spec
}

fn is_title_request(body: &serde_json::Value) -> bool {
    body["tools"].as_array().is_none_or(|t| t.is_empty()) && body["max_tokens"].as_u64() == Some(64)
}

fn first_turn_then_second(s: &mut Session, first_reply: &str, second_reply: &str) {
    s.wait_for("first frame", |s| s.status().contains("input"));
    type_line(s, "please investigate the build failure in CI");
    s.wait_for("first reply", |s| {
        screen_has(s, &format!("⏺ {first_reply}"))
    });
    s.wait_for("first turn ended", |s| s.status().contains("input"));
    type_line(s, "and the second step");
    s.wait_for("second reply", |s| {
        screen_has(s, &format!("⏺ {second_reply}"))
    });
    s.wait_for("second turn ended", |s| s.status().contains("input"));
}

#[test]
fn a_new_interactive_session_asks_once_for_an_auto_title_and_the_window_title_shows_it() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    let state = tempfile::tempdir().expect("state");
    let provider = MockProvider::start(vec![
        Step::Text("first reply".into()),
        Step::Text("排查构建失败".into()),
        Step::Text("second reply".into()),
    ]);
    let dir = tempfile::tempdir().expect("workspace");
    let mut s = Session::start(metask_spawn(&provider, state.path()), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    type_line(&mut s, "please investigate the build failure in CI");
    s.wait_for("first reply", |s| screen_has(s, "⏺ first reply"));
    s.wait_for("first turn ended", |s| s.status().contains("input"));
    s.wait_for("auto title in the window title", |s| {
        s.count("\x1b]0;排查构建失败 · metacodes\x07".as_bytes()) == 1
    });
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 2, "{}", s.dump());
    assert!(!is_title_request(&bodies[0]), "{}", bodies[0]);
    assert!(is_title_request(&bodies[1]), "{}", bodies[1]);

    type_line(&mut s, "and the second step");
    s.wait_for("second reply", |s| screen_has(s, "⏺ second reply"));
    s.wait_for("second turn ended", |s| s.status().contains("input"));
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 3, "{}", s.dump());
    assert!(!is_title_request(&bodies[2]), "{}", bodies[2]);
    quit(&mut s);
}

#[test]
fn auto_title_false_in_config_json_keeps_the_session_to_its_own_requests() {
    let state = tempfile::tempdir().expect("state");
    std::fs::write(state.path().join("config.json"), "{\"auto_title\":false}\n")
        .expect("config.json");
    let provider = MockProvider::start(vec![
        Step::Text("first reply".into()),
        Step::Text("second reply".into()),
    ]);
    let dir = tempfile::tempdir().expect("workspace");
    let mut s = Session::start(metask_spawn(&provider, state.path()), dir);
    first_turn_then_second(&mut s, "first reply", "second reply");
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 2, "{}", s.dump());
    assert!(bodies.iter().all(|b| !is_title_request(b)), "{bodies:#?}");
    let texts = kernel_support::user_texts(&bodies[1]);
    assert!(
        texts.iter().any(|t| t == "and the second step"),
        "{texts:#?}"
    );
    quit(&mut s);
}

#[test]
fn metacodes_auto_title_0_keeps_the_session_to_its_own_requests() {
    let state = tempfile::tempdir().expect("state");
    let provider = MockProvider::start(vec![
        Step::Text("first reply".into()),
        Step::Text("second reply".into()),
    ]);
    let dir = tempfile::tempdir().expect("workspace");
    let mut spec = metask_spawn(&provider, state.path());
    spec.env
        .push(("METACODES_AUTO_TITLE".to_string(), "0".to_string()));
    let mut s = Session::start(spec, dir);
    first_turn_then_second(&mut s, "first reply", "second reply");
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 2, "{}", s.dump());
    assert!(bodies.iter().all(|b| !is_title_request(b)), "{bodies:#?}");
    quit(&mut s);
}

#[test]
#[cfg_attr(
    windows,
    ignore = "#1785: under ConPTY the Ctrl-C it writes does not always reach the interface"
)]
fn a_bare_resume_in_a_terminal_lists_the_real_saved_sessions_and_enter_resumes_the_latest() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    let state = tempfile::tempdir().expect("state");
    let provider = MockProvider::start(vec![
        Step::Text("older reply".into()),
        Step::Text("latest reply".into()),
        Step::Text("resumed reply".into()),
    ]);
    let mut dir = tempfile::tempdir().expect("workspace");
    for (prompt, answer) in [
        ("older notes", "⏺ older reply"),
        ("fix the build", "⏺ latest reply"),
    ] {
        let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
        s.wait_for("first frame", |s| s.status().contains("input"));
        let asked = provider.bodies().len();
        type_line(&mut s, prompt);
        s.wait_for("request", |_| provider.bodies().len() > asked);
        s.wait_for("answer", |s| screen_has(s, answer));
        s.wait_for("run ended", |s| s.status().contains("input"));
        dir = std::mem::replace(&mut s.dir, tempfile::tempdir().expect("swap"));
        quit(&mut s);
    }
    assert_eq!(provider.bodies().len(), 2);

    let mut spec = kernel_spawn(&provider, state.path(), None);
    spec.args.push("--resume".to_string());
    let mut s = Session::start(spec, dir);
    s.wait_for("picker at startup", |s| screen_has(s, "Resume a session"));
    s.wait_for("latest row highlighted", |s| {
        s.lines()
            .iter()
            .any(|l| l.contains('❯') && l.contains("fix the build"))
    });
    assert!(screen_has(&s, "older notes"), "{}", s.dump());
    assert!(
        !s.lines().iter().any(|l| l
            .split(|c: char| !c.is_ascii_hexdigit())
            .any(|tok| tok.len() == 24)),
        "{}",
        s.dump()
    );
    s.send(ENTER);
    s.wait_for("picker closed", |s| !screen_has(s, "Resume a session"));
    s.wait_for("resumed history", |s| screen_has(s, "⏺ latest reply"));
    type_line(&mut s, "and now?");
    s.wait_for("answer", |s| screen_has(s, "⏺ resumed reply"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    quit(&mut s);
    let texts = kernel_support::user_texts(&provider.bodies()[2]);
    assert!(texts.iter().any(|t| t == "fix the build"), "{texts:#?}");
    assert!(!texts.iter().any(|t| t == "older notes"), "{texts:#?}");
}

fn metask_resume_spawn(
    provider: &MockProvider,
    state: &std::path::Path,
    title: &str,
) -> Spawn<'static> {
    let mut spec = metask_spawn(provider, state);
    spec.args.push(format!("--resume={title}"));
    spec
}

#[test]
fn a_resumed_session_without_a_title_asks_once_after_its_next_turn_and_a_titled_one_never_does() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    let state = tempfile::tempdir().expect("state");
    let provider = MockProvider::start(vec![
        Step::Text("first reply".into()),
        Step::Text("second reply".into()),
        Step::Text("构建失败排查".into()),
        Step::Text("third reply".into()),
    ]);
    let dir = tempfile::tempdir().expect("workspace");
    let mut spec = metask_spawn(&provider, state.path());
    spec.env
        .push(("METACODES_AUTO_TITLE".to_string(), "0".to_string()));
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    type_line(&mut s, "please investigate the build failure in CI");
    s.wait_for("first reply", |s| screen_has(s, "⏺ first reply"));
    s.wait_for("first turn ended", |s| s.status().contains("input"));
    let dir = std::mem::replace(&mut s.dir, tempfile::tempdir().expect("swap"));
    quit(&mut s);
    assert_eq!(provider.bodies().len(), 1);

    let mut s = Session::start(
        metask_resume_spawn(
            &provider,
            state.path(),
            "please investigate the build failure in CI",
        ),
        dir,
    );
    wait_resumed(&mut s);
    s.wait_for("the first reply", |s| screen_has(s, "⏺ first reply"));
    type_line(&mut s, "and the second step");
    s.wait_for("second reply", |s| screen_has(s, "⏺ second reply"));
    s.wait_for("auto title in the window title", |s| {
        s.count("\x1b]0;构建失败排查 · metacodes\x07".as_bytes()) == 1
    });
    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 3, "{}", s.dump());
    assert!(is_title_request(&bodies[2]), "{}", bodies[2]);
    let excerpt = bodies[2].to_string();
    assert!(
        excerpt.contains("please investigate the build failure in CI"),
        "{excerpt}"
    );
    assert!(!excerpt.contains("and the second step"), "{excerpt}");
    let dir = std::mem::replace(&mut s.dir, tempfile::tempdir().expect("swap"));
    quit(&mut s);

    let mut s = Session::start(
        metask_resume_spawn(&provider, state.path(), "构建失败排查"),
        dir,
    );
    wait_resumed(&mut s);
    s.wait_for("the second reply", |s| screen_has(s, "⏺ second reply"));
    type_line(&mut s, "one more step");
    s.wait_for("third reply", |s| screen_has(s, "⏺ third reply"));
    s.wait_for("third turn ended", |s| s.status().contains("input"));
    quit(&mut s);
    let bodies = provider.bodies();
    assert_eq!(
        bodies.len(),
        4,
        "a titled resumed session asked for a title"
    );
    assert!(!is_title_request(&bodies[3]), "{}", bodies[3]);
}

#[test]
fn a_resume_that_cannot_open_the_session_names_it_once_and_exits_1() {
    if kernel_support::skip_below_abi_revision(37) {
        return;
    }
    let state = tempfile::tempdir().expect("state");
    let home = tempfile::tempdir().expect("home");
    let work = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![Step::Text("first reply".into())]);
    let first = piped_run(
        &provider,
        state.path(),
        home.path(),
        work.path(),
        &[],
        b"fix the build\n",
    );
    assert!(first.status.success(), "{first:?}");
    let meta = files_named(state.path(), "meta.json")
        .into_iter()
        .next()
        .expect("saved meta.json");
    let text = std::fs::read_to_string(&meta).expect("read meta");
    assert!(text.contains("\"format_version\":1"), "{text}");
    std::fs::write(
        &meta,
        text.replace("\"format_version\":1", "\"format_version\":2"),
    )
    .expect("write meta");

    let out = piped_run(
        &provider,
        state.path(),
        home.path(),
        work.path(),
        &["--resume", "fix the build"],
        b"again\n",
    );
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(1), "{stderr}");
    let line = stderr
        .lines()
        .find(|l| l.starts_with("error: "))
        .unwrap_or_else(|| panic!("{stderr}"));
    assert!(
        line.starts_with("error: cannot resume session 'fix the build': "),
        "{stderr}"
    );
    assert!(!stderr.contains("error: error:"), "{stderr}");
    assert!(!has_session_id(&stderr), "{stderr}");
    assert_eq!(provider.bodies().len(), 1);
}

#[test]
fn the_full_screen_says_once_that_a_sandbox_in_the_settings_is_not_used() {
    let notice = metacodes_tui::app::startup::SANDBOX_UNUSED;
    let provider = MockProvider::start(vec![]);
    let state = tempfile::tempdir().expect("state");
    let work = tempfile::tempdir().expect("workspace");
    let mut spec = kernel_spawn(&provider, state.path(), None);
    spec.cols = 200;
    spec.env.push((
        metacodes_tui::app::startup::SANDBOX_UNUSED_ENV.into(),
        "1".into(),
    ));
    let mut s = Session::start(spec, work);
    let shown = |s: &Session| s.lines().iter().filter(|l| l.contains(notice)).count();
    s.wait_to_show("the notice", 1, shown);
    s.wait_for("the prompt", |s| screen_has(s, PLACEHOLDER));
    assert_eq!(shown(&s), 1, "{}", s.dump());
    quit(&mut s);
    s.wait_to_show("the conversation left in the terminal", 1, shown);
    let beside_it = |s: &Session| {
        s.lines()
            .iter()
            .filter(|l| l.contains(notice) && !l.contains('⎿'))
            .count()
    };
    assert_eq!(beside_it(&s), 0, "{}", s.dump());
}

const OVERSIZE_MARK: &str = "OVERSIZE-MARK";
const LEFT_OUT: &str = "a message too large for the window left out of the conversation";
const CTRL_U: &[u8] = b"\x15";

fn oversized_text() -> String {
    let mut text = String::from(OVERSIZE_MARK);
    text.push_str(&"h".repeat(1024 * 1024));
    text
}

fn paste_in_chunks(s: &mut Session, text: &str) {
    let bytes = bracketed_paste(text);
    for chunk in bytes.chunks(16 * 1024) {
        s.send(chunk);
        s.settle(std::time::Duration::ZERO);
    }
}

fn saved_transcripts_with_mark(state: &std::path::Path) -> Vec<std::path::PathBuf> {
    files_named(state, "transcript.jsonl")
        .into_iter()
        .filter(|p| {
            std::fs::read_to_string(p)
                .map(|t| t.contains(OVERSIZE_MARK))
                .unwrap_or(false)
        })
        .collect()
}

#[test]
#[cfg_attr(
    windows,
    ignore = "#1784: under ConPTY the frame mark arrives before the screen it marks"
)]
fn a_paste_too_large_for_the_window_is_not_sent_and_goes_back_to_the_input_box() {
    if kernel_support::skip_below_kernel_version((0, 23, 1), LEFT_OUT) {
        return;
    }
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![Step::Text("small answer".into())]);
    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    paste_in_chunks(&mut s, &oversized_text());
    s.wait_for("placeholder", |s| {
        s.draft_lines().concat().starts_with("[Pasted text #")
    });
    let placeholder = s.draft_lines().concat();
    s.send(ENTER);
    s.wait_for("refusal", |s| {
        screen_has(s, "Not sent: The message is about")
    });
    s.wait_for("back to input", |s| s.status().contains("input"));
    assert_eq!(s.draft_lines().concat(), placeholder, "{}", s.dump());
    assert!(
        screen_has(&s, "Your text is back in the input box."),
        "{}",
        s.dump()
    );
    assert!(!screen_has(&s, "/retry"), "{}", s.dump());
    assert!(provider.bodies().is_empty());
    assert!(saved_transcripts_with_mark(state.path()).is_empty());

    s.send(CTRL_U);
    s.wait_for("empty draft", |s| s.draft_lines().concat().is_empty());
    type_line(&mut s, "hi");
    s.wait_for("answer", |s| screen_has(s, "⏺ small answer"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    quit(&mut s);

    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 1);
    let texts = kernel_support::user_texts(&bodies[0]);
    assert!(texts.iter().any(|t| t.trim() == "hi"), "{texts:#?}");
    assert!(
        !texts.iter().any(|t| t.contains(OVERSIZE_MARK)),
        "{texts:#?}"
    );
    assert!(saved_transcripts_with_mark(state.path()).is_empty());
}

fn append_unanswered_oversized_message(state: &std::path::Path) -> String {
    let transcripts = files_named(state, "transcript.jsonl");
    assert_eq!(transcripts.len(), 1, "{transcripts:?}");
    let path = &transcripts[0];
    let saved = std::fs::read_to_string(path).expect("transcript");
    let line = saved
        .lines()
        .find(|l| l.contains("\"role\":\"user\"") && l.contains("hello"))
        .expect("the first message's line");
    let mut record: serde_json::Value = serde_json::from_str(line).expect("record");
    let mut replaced = 0;
    for block in record["blocks"].as_array_mut().expect("blocks") {
        if block["type"] == "text" && block["text"] == "hello" {
            block["text"] = serde_json::Value::String(oversized_text());
            replaced += 1;
        }
    }
    assert_eq!(replaced, 1, "{line}");
    let mut out = saved.clone();
    if !out.ends_with('\n') {
        out.push('\n');
    }
    out.push_str(&record.to_string());
    out.push('\n');
    std::fs::write(path, out).expect("write transcript");
    let meta_path = path.with_file_name("meta.json");
    let mut meta: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&meta_path).expect("meta")).expect("meta");
    if let Some(count) = meta["message_count"].as_u64() {
        meta["message_count"] = json!(count + 1);
    }
    std::fs::write(&meta_path, meta.to_string()).expect("write meta");
    path.parent()
        .and_then(|d| d.file_name())
        .and_then(|n| n.to_str())
        .expect("session id")
        .to_string()
}

#[test]
#[cfg_attr(
    windows,
    ignore = "#1784: under ConPTY the resumed first frame is not on the screen when its mark arrives"
)]
fn a_resumed_session_stuck_on_an_oversized_unanswered_message_is_freed_by_rewind() {
    if kernel_support::skip_below_kernel_version((0, 23, 1), LEFT_OUT) {
        return;
    }
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![
        Step::Text("first answer".into()),
        Step::Text("answer after the rewind".into()),
    ]);
    let mut s = Session::start(kernel_spawn(&provider, state.path(), None), dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    type_line(&mut s, "hello");
    s.wait_for("answer", |s| screen_has(s, "⏺ first answer"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    let dir = std::mem::replace(&mut s.dir, tempfile::tempdir().expect("swap"));
    quit(&mut s);
    drop(s);
    let id = append_unanswered_oversized_message(state.path());

    let mut s = Session::start(kernel_spawn(&provider, state.path(), Some(&id)), dir);
    s.wait_for("resumed", |s| s.status().contains("input"));
    type_line(&mut s, "next one");
    s.wait_for("refusal", |s| screen_has(s, "Not sent: An earlier message"));
    s.wait_for("back to input", |s| s.status().contains("input"));
    assert!(screen_has(&s, "/rewind"), "{}", s.dump());
    assert!(screen_has(&s, "/clear"), "{}", s.dump());
    assert!(!screen_has(&s, "/retry"), "{}", s.dump());
    assert_eq!(s.draft_lines().concat(), "next one", "{}", s.dump());
    assert_eq!(provider.bodies().len(), 1);

    s.send(CTRL_U);
    s.wait_for("empty draft", |s| s.draft_lines().concat().is_empty());
    type_line(&mut s, "/rewind");
    s.wait_for("rewound", |s| screen_has(s, "Removed your last message"));
    s.wait_for("text back", |s| {
        s.draft_lines().concat().starts_with("[Pasted text #")
    });
    assert_eq!(provider.bodies().len(), 1);

    s.send(CTRL_U);
    s.wait_for("empty draft", |s| s.draft_lines().concat().is_empty());
    type_line(&mut s, "after");
    s.wait_for("answer", |s| screen_has(s, "⏺ answer after the rewind"));
    s.wait_for("run ended", |s| s.status().contains("input"));
    quit(&mut s);

    let bodies = provider.bodies();
    assert_eq!(bodies.len(), 2);
    let texts = kernel_support::user_texts(&bodies[1]);
    assert!(texts.iter().any(|t| t.trim() == "after"), "{texts:#?}");
    assert!(
        !texts.iter().any(|t| t.contains(OVERSIZE_MARK)),
        "{texts:#?}"
    );
    assert!(saved_transcripts_with_mark(state.path()).is_empty());
}

#[test]
#[cfg(unix)]
fn enter_while_waiting_for_background_job_ends_wait_and_sends_message() {
    let state = tempfile::tempdir().expect("state");
    let dir = tempfile::tempdir().expect("workspace");
    let provider = MockProvider::start(vec![
        Step::Tool(
            "Bash".into(),
            json!({"command": "sleep 30", "run_in_background": true}),
        ),
        Step::Text("started bg".into()),
        Step::Text("got follow up".into()),
    ]);
    let mut spec = kernel_spawn(&provider, state.path(), None);
    for arg in &mut spec.args {
        if arg == "default" {
            *arg = "bypass".to_string();
        }
    }
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    type_line(&mut s, "start bg");
    s.wait_for("waiting for background job", |s| {
        screen_has(s, "waiting for background job")
    });
    type_line(&mut s, "next prompt");
    let replied = s.try_wait_for(std::time::Duration::from_secs(5), |s| {
        screen_has(s, "⏺ got follow up")
    });
    assert!(
        replied,
        "pressing Enter while waiting for background job did not end the wait\n{}",
        s.dump()
    );
    s.wait_for("waiting for background job again", |s| {
        s.status().contains("generating") && screen_has(s, "waiting for background job")
    });
    s.send(CTRL_C);
    s.wait_for("idle after interrupt", |s| s.status().contains("input"));
    quit(&mut s);
}
