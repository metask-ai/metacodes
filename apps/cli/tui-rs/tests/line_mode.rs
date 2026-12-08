mod common;

use std::io::Write;
use std::process::Command;
use std::process::Stdio;
use std::sync::mpsc;
use std::time::Duration;

use common::*;
use metacodes_tui::app::UiState;
use metacodes_tui::app::lines;
use metacodes_tui::app::lines::Accumulator;
use metacodes_tui::app::lines::LineMode;
use metacodes_tui::app::lines::Recv;
use metacodes_tui::app::lines::Status;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::fake::FakeKernel;
use metacodes_tui::kernel::fake::Pace;
use metacodes_tui::kernel::fake::Script;

fn line_mode(script: &str, input: &str) -> (String, Vec<String>) {
    let (out, kernel) = line_mode_with(script, input, |_| {});
    (out, kernel.inputs)
}

fn line_mode_with(
    script: &str,
    input: &str,
    prepare: impl FnOnce(&mut FakeKernel),
) -> (String, FakeKernel) {
    let (tx, rx) = mpsc::channel::<KernelMsg>();
    let mut kernel = FakeKernel::new(
        Script::parse(script).unwrap(),
        Pace::Instant,
        std::sync::Arc::new(move |m| {
            let _ = tx.send(m);
        }),
    );
    prepare(&mut kernel);
    let mut state = UiState::new(kernel.session_info(), 80, 24);
    let mut out = Vec::new();
    let mut reader = std::io::Cursor::new(input.as_bytes().to_vec());
    let mut recv = |wait: Duration| match rx.recv_timeout(wait) {
        Ok(m) => Recv::Msg(m),
        Err(mpsc::RecvTimeoutError::Timeout) => Recv::Timeout,
        Err(mpsc::RecvTimeoutError::Disconnected) => Recv::Closed,
    };
    let mut mode = LineMode::new(&mut state, &mut kernel, 80);
    mode.banner(false, &mut out).unwrap();
    mode.run(&mut reader, &mut out, &mut recv).unwrap();
    (String::from_utf8(out).unwrap(), kernel)
}

#[test]
fn piped_feedback_is_sent_after_its_answers() {
    let (out, kernel) = line_mode_with("", "/feedback piped idea\nn\n", |k| {
        k.feedback_replies
            .push_back(Ok(r#"{"key":"k","outcome":"accepted","id":"FB-9"}"#.into()));
    });
    assert_eq!(kernel.feedback_calls.len(), 1, "{out}");
    assert_eq!(
        kernel.feedback_calls[0].0[..4],
        ["feedback", "send", "--kind", "suggestion"]
    );
    assert!(out.contains("Thanks! Sent as FB-9."), "{out}");
}

#[test]
fn only_a_terminal_that_is_not_dumb_gets_the_tui() {
    assert!(lines::draws_tui(true, Some("xterm-256color")));
    assert!(lines::draws_tui(true, None));
    assert!(!lines::draws_tui(true, Some("dumb")));
    assert!(!lines::draws_tui(false, Some("xterm-256color")));
}

#[test]
fn backslash_and_triple_quotes_continue_the_input() {
    let mut acc = Accumulator::default();
    assert_eq!(acc.feed_line("first \\"), Status::More);
    assert_eq!(acc.feed_line("second"), Status::Done);
    assert_eq!(acc.finish(), "first \nsecond");
    assert_eq!(acc.feed_line("\"\"\""), Status::More);
    assert_eq!(acc.feed_line("a \\"), Status::More);
    assert_eq!(acc.feed_line("b"), Status::More);
    assert_eq!(acc.feed_line("\"\"\"  "), Status::Done);
    assert_eq!(acc.finish(), "a \\\nb\n");
    assert_eq!(acc.feed_line("plain"), Status::Done);
    assert_eq!(acc.finish(), "plain");
}

#[test]
fn piped_lines_run_turns_and_eof_says_goodbye() {
    let script = "await-input\nassistant hello from the kernel\nend\nawait-input\nassistant second answer\nend\n";
    let (out, inputs) = line_mode(script, "hi\n\nmore \\\nlines\n");
    assert!(out.starts_with(lines::PLAIN_BANNER), "{out}");
    assert!(out.contains("hello from the kernel"), "{out}");
    assert!(out.contains("second answer"), "{out}");
    assert!(out.ends_with("> Goodbye!\n"), "{out}");
    assert!(!out.contains("❯ hi"), "{out}");
    assert_eq!(inputs, vec!["hi".to_string(), "more \nlines".to_string()]);
    assert_eq!(out.matches("> ").count(), 4, "{out}");
}

#[test]
fn exit_says_goodbye_and_help_prints_a_report() {
    let (out, inputs) = line_mode("", "/help\n/exit\nnever\n");
    assert!(out.contains(lines::HELP_INTRO), "{out}");
    assert!(out.contains("Commands\n  /add-dir <path>"), "{out}");
    assert!(out.contains("Shortcuts\n"), "{out}");
    assert!(out.ends_with("Goodbye!\n"), "{out}");
    assert!(inputs.is_empty());
}

#[test]
fn a_permission_request_without_a_terminal_is_refused() {
    let script =
        "await-input\npermission Bash {\"command\":\"ls\"}\nassistant after the answer\nend\n";
    let (out, _) = line_mode(script, "go\n");
    assert!(out.contains("after the answer"), "{out}");
    assert!(out.ends_with("Goodbye!\n"), "{out}");
}

#[test]
fn help_report_lists_visible_commands_and_skills() {
    let mut state = UiState::new(
        metacodes_tui::kernel::SessionInfo {
            version: "0".into(),
            model: "m".into(),
            model_line: "m".into(),
            cwd: "/w".into(),
            permission_mode: "default".into(),
            ..Default::default()
        },
        80,
        24,
    );
    state
        .skill_rows
        .push(metacodes_tui::composer::complete::SlashCmd {
            name: "/deploy",
            desc: "Ship it",
            hint: "",
            takes_args: false,
            hidden: false,
            arg_of: "",
        });
    let report = lines::help_report(&state, 80);
    assert!(report.contains("Skills\n  /deploy"), "{report}");
    for cmd in metacodes_tui::composer::complete::TABLE {
        if cmd.hidden {
            assert!(
                !report.contains(&format!("  {} ", cmd.name)),
                "{}",
                cmd.name
            );
        }
    }
}

fn piped(args: &[&str], input: &str, env: &[(&str, &str)]) -> (String, i32) {
    let dir = tempfile::tempdir().unwrap();
    let mut cmd = Command::new(BIN);
    cmd.args(args)
        .env_clear()
        .env("HOME", dir.path())
        .env("PATH", std::env::var("PATH").unwrap_or_default())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    for (k, v) in env {
        cmd.env(k, v);
    }
    let mut child = cmd.spawn().unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(input.as_bytes())
        .unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    loop {
        if child.try_wait().unwrap().is_some() {
            break;
        }
        if std::time::Instant::now() > deadline {
            let _ = child.kill();
            panic!("line mode did not exit");
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let out = child.wait_with_output().unwrap();
    (
        String::from_utf8_lossy(&out.stdout).into_owned(),
        out.status.code().unwrap_or(-1),
    )
}

#[test]
fn the_program_reads_piped_stdin_without_the_full_screen() {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("s.script");
    std::fs::write(&script, "await-input\nassistant piped answer\nend\n").unwrap();
    let (out, code) = piped(
        &[
            "--fake-script",
            script.to_str().unwrap(),
            "--pace",
            "instant",
        ],
        "question\n",
        &[("TERM", "xterm-256color")],
    );
    assert_eq!(code, 0, "{out}");
    assert!(out.starts_with(lines::PLAIN_BANNER), "{out:?}");
    assert!(out.contains("piped answer"), "{out:?}");
    assert!(out.ends_with("Goodbye!\n"), "{out:?}");
    assert!(!out.contains("\x1b["), "{out:?}");
}

#[test]
fn term_dumb_gets_the_line_prompt_and_no_terminal_sequences() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("s.script");
    std::fs::write(
        &path,
        "pace instant\nawait-input\nassistant dumb answer\nend\n",
    )
    .unwrap();
    let spec = Spawn {
        program: BIN,
        args: vec!["--fake-script".into(), path.to_string_lossy().into_owned()],
        cols: 80,
        rows: 24,
        answers: Answers {
            kitty: true,
            da1: true,
        },
        env: vec![("TERM".to_string(), "dumb".to_string())],
    };
    let mut s = Session::start(spec, dir);
    s.wait_for("line prompt", |s| s.lines().iter().any(|l| l == ">"));
    s.send(b"hello\r");
    s.wait_for("answer", |s| {
        s.lines().iter().any(|l| l.contains("dumb answer"))
    });
    s.send(b"/exit\r");
    s.wait_for("goodbye", |s| s.lines().iter().any(|l| l == "Goodbye!"));
    assert_eq!(s.wait_exit(), 0);
    assert_eq!(s.count(b"\x1b[?1049h"), 0);
    assert_eq!(s.count(b"\x1b[?2026h"), 0);
    assert_eq!(s.count(b"\x1b]11;?"), 0);
    assert_eq!(s.count(b"\x1b[?u"), 0);
    let lines = s.lines();
    assert!(lines[0].starts_with("╭─ metacodes v"), "{lines:#?}");
    assert_eq!(lines[4], "", "{lines:#?}");
    assert!(lines[5].starts_with('>'), "{lines:#?}");
}

#[test]
fn skills_without_a_terminal_print_a_report() {
    let catalog = r#"{"skills":[{"invocation_name":"tidy","description":"Tidies   files\nquickly","source":{"source_scope":"workspace"},"user_invocable":true},{"invocation_name":"auto","description":"Runs itself","source":{"source_scope":"personal"},"user_invocable":false}],"issues":[{"kind":"invalid","code":"invalid_definition","skill_policy_key":"broken","reason":"missing_name"},{"kind":"conflict","code":"source_conflict","skill_policy_key":null,"reason":null}]}"#;
    let states = r#"{"states":[{"name":"tidy","state":"on"},{"name":"auto","state":"off"}]}"#;
    let run = |catalog: Option<&str>| {
        let (tx, rx) = mpsc::channel::<KernelMsg>();
        let mut kernel = FakeKernel::new(
            Script::parse("").unwrap(),
            Pace::Instant,
            std::sync::Arc::new(move |m| {
                let _ = tx.send(m);
            }),
        );
        use metacodes_tui::kernel::Slot;
        match catalog {
            Some(c) => kernel.json.insert(Slot::SkillCatalog, Ok(c.into())),
            None => kernel.json.insert(Slot::SkillCatalog, Err("down".into())),
        };
        kernel.json.insert(Slot::SkillOverrides, Ok(states.into()));
        let mut state = UiState::new(kernel.session_info(), 80, 24);
        state.state_root = Some("/state".into());
        let mut out = Vec::new();
        let mut reader = std::io::Cursor::new(b"/skills\n".to_vec());
        let mut recv = |wait: Duration| match rx.recv_timeout(wait) {
            Ok(m) => Recv::Msg(m),
            Err(mpsc::RecvTimeoutError::Timeout) => Recv::Timeout,
            Err(mpsc::RecvTimeoutError::Disconnected) => Recv::Closed,
        };
        let mut mode = LineMode::new(&mut state, &mut kernel, 80);
        mode.run(&mut reader, &mut out, &mut recv).unwrap();
        assert!(state.skills_dialog.is_none());
        String::from_utf8(out).unwrap()
    };
    assert_eq!(
        run(Some(catalog)),
        "> Skills (2):\n  /tidy (project) Tidies files quickly\n  /auto (user [model only] · off) Runs itself\nNot loaded (2):\n  broken: invalid_definition / missing_name\n  (invalid name): source_conflict\n> Goodbye!\n"
    );
    assert_eq!(
        run(Some(r#"{"skills":[],"issues":[]}"#)),
        "> No skills installed. Put <name>/SKILL.md under any of:\n  /state/skills  ~/.agents/skills  ~/.claude/skills  ~/.codex/skills\n  <project>/.metacodes/skills  .agents/skills  .claude/skills  .codex/skills\n> Goodbye!\n"
    );
    assert_eq!(
        run(None),
        "> Skills unavailable (catalog not loaded; run with METACODES_LOG=warn for the reason)\n> Goodbye!\n"
    );
}
