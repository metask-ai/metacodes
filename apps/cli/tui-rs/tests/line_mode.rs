mod common;

use std::io::Write;
use std::process::Command;
use std::process::Stdio;
use std::sync::mpsc;
use std::time::Duration;

use common::*;
use metacodes_tui::app::UiState;
use metacodes_tui::app::answer_queue::AnswerQueue;
use metacodes_tui::app::lines;
use metacodes_tui::app::lines::Accumulator;
use metacodes_tui::app::lines::LineMode;
use metacodes_tui::app::lines::Recv;
use metacodes_tui::app::lines::Status;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::UiResponse;
use metacodes_tui::kernel::event::PermissionChoice;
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
fn a_route_switch_reported_when_the_turn_ends_is_printed_in_line_mode() {
    let switched = "Switched GLM-5.3-Flash-Nice to Chat Completions: the Metask gateway now offers it only there.";
    let script = "await-input\nassistant hello from the kernel\nend\n";
    let (out, _) = line_mode_with(script, "hi\n", |k| k.route_notices.push(switched.into()));
    let shown = out.replace('\n', " ");
    assert!(shown.contains(switched), "{out}");
    assert_eq!(out.matches("Switched ").count(), 1, "{out}");
    assert!(out.ends_with("> Goodbye!\n"), "{out}");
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
fn escape_sequences_in_tool_output_reach_line_mode_output_inert() {
    let script = format!(
        "await-input\ntool Bash {{\"command\":\"printf '\\u001b]52;c;aGk=\\u0007'\"}}\nresult {INJECTED} done\ntool BashOutput {{\"bash_id\":\"1\"}}\nresult {INJECTED} polled\ntool mcp__demo__fetch {{\"url\":\"x\"}}\nresult {INJECTED} fetched\nassistant {INJECTED} said\nend\n"
    );
    let (out, _) = line_mode(&script, "go\n");
    assert!(out.contains("]52;c;aGk="), "{out:?}");
    assert!(out.contains("tinted"), "{out:?}");
    assert_eq!(out.matches("INJECTED-TITLE").count(), 3, "{out:?}");
    assert!(out.contains("said"), "{out:?}");
    for c in out.chars() {
        assert!(
            !c.is_control() || c == '\n' || c == '\t',
            "{c:?} in {out:?}"
        );
    }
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

fn line_mode_answering(script: &str, input: &str, queue: &str) -> (String, String, FakeKernel) {
    let (tx, rx) = mpsc::channel::<KernelMsg>();
    let mut kernel = FakeKernel::new(
        Script::parse(script).unwrap(),
        Pace::Instant,
        std::sync::Arc::new(move |m| {
            let _ = tx.send(m);
        }),
    );
    let mut state = UiState::new(kernel.session_info(), 80, 24);
    let mut out = Vec::new();
    let mut notes = Vec::new();
    let mut queue = AnswerQueue::parse(queue);
    let mut reader = std::io::Cursor::new(input.as_bytes().to_vec());
    let mut recv = |wait: Duration| match rx.recv_timeout(wait) {
        Ok(m) => Recv::Msg(m),
        Err(mpsc::RecvTimeoutError::Timeout) => Recv::Timeout,
        Err(mpsc::RecvTimeoutError::Disconnected) => Recv::Closed,
    };
    let mut mode = LineMode::new(&mut state, &mut kernel, 80).answering(&mut queue, &mut notes);
    mode.run(&mut reader, &mut out, &mut recv).unwrap();
    (
        String::from_utf8(out).unwrap(),
        String::from_utf8(notes).unwrap(),
        kernel,
    )
}

fn permission_choices(kernel: &FakeKernel) -> Vec<PermissionChoice> {
    kernel
        .answers
        .iter()
        .map(|a| match a {
            UiResponse::Permission { choice, .. } => *choice,
            other => panic!("not a permission answer: {other:?}"),
        })
        .collect()
}

#[test]
fn queued_answers_settle_permission_requests_in_order_and_deny_once_used_up() {
    let script = "await-input\npermission Bash {\"command\":\"ls\"}\npermission Write {}\npermission Edit {}\npermission Read {}\npermission Glob {}\nassistant after the answers\nend\n";
    let (out, notes, kernel) = line_mode_answering(script, "go\n", "  y \r\n\nA\nno\nYes\n");
    assert!(out.contains("after the answers"), "{out}");
    assert_eq!(
        permission_choices(&kernel),
        [
            PermissionChoice::AllowOnce,
            PermissionChoice::AllowOnce,
            PermissionChoice::DenyOnce,
            PermissionChoice::AllowOnce,
            PermissionChoice::DenyOnce,
        ]
    );
    assert_eq!(
        notes,
        "[Permission] Bash: queued answer 'y' -> allowed\n\
         [Permission] Write: queued answer 'A' -> allowed\n\
         [Permission] Edit: queued answer 'no' -> denied\n\
         [Permission] Read: queued answer 'Yes' -> allowed\n\
         [Permission] Glob: answer queue used up -> denied\n"
    );
}

#[test]
fn queued_answers_to_a_credential_to_file_request_name_the_reason() {
    let script = "await-input\npermission-credential Bash {\"command\":\"security find-generic-password -s x -w > pw.txt\"}\npermission-credential Bash {\"command\":\"security export -o kc.p12\"}\nassistant after the answers\nend\n";
    let (out, notes, kernel) = line_mode_answering(script, "go\n", "y\n");
    assert!(out.contains("after the answers"), "{out}");
    assert_eq!(
        permission_choices(&kernel),
        [PermissionChoice::AllowOnce, PermissionChoice::DenyOnce]
    );
    assert_eq!(
        notes,
        "[Permission] Bash: queued answer 'y' -> allowed (Writes a stored password to a file or exports a keychain, so it asks in every mode.)\n\
         [Permission] Bash: answer queue used up -> denied (Writes a stored password to a file or exports a keychain, so it asks in every mode.)\n"
    );
}

#[test]
fn queued_answers_pick_options_by_number_or_take_the_text() {
    let ask = r#"ask [{"question":"Color?","options":[{"label":"Red"},{"label":"Blue"}]},{"question":"Sizes?","multi":true,"options":[{"label":"S"},{"label":"M"},{"label":"L"}]},{"question":"Name?","options":[{"label":"Ann"}]},{"question":"Pets?","multi":true,"options":[{"label":"Cat"},{"label":"Dog"}]},{"question":"Last?","options":[{"label":"First"},{"label":"Second"}]}]"#;
    let script = format!("await-input\n{ask}\nassistant done\nend\n");
    let (out, notes, kernel) = line_mode_answering(&script, "go\n", "2\n1, 3\nThe blue one\n1,9\n");
    assert!(out.contains("done"), "{out}");
    assert_eq!(notes, "");
    assert_eq!(
        kernel.answers,
        [UiResponse::Answers(vec![
            vec!["Blue".to_string()],
            vec!["S".to_string(), "L".to_string()],
            vec!["The blue one".to_string()],
            vec!["1,9".to_string()],
            vec!["First".to_string()],
        ])]
    );
}

#[test]
fn piped_sessions_take_permission_answers_from_metacodes_answers() {
    let dir = tempfile::tempdir().unwrap();
    let script = dir.path().join("s.script");
    std::fs::write(
        &script,
        "await-input\npermission Bash {\"command\":\"ls\"}\npermission Write {}\nassistant piped answer\nend\n",
    )
    .unwrap();
    let answers = dir.path().join("answers");
    std::fs::write(&answers, "y\n").unwrap();
    let args = [
        "--fake-script",
        script.to_str().unwrap(),
        "--pace",
        "instant",
    ];
    let (out, err, code) = piped_with_errors(
        &args,
        "question\n",
        &[("METACODES_ANSWERS", answers.to_str().unwrap())],
    );
    assert_eq!(code, 0, "{out}{err}");
    assert!(out.contains("piped answer"), "{out:?}");
    assert_eq!(
        err,
        "[Permission] Bash: queued answer 'y' -> allowed\n[Permission] Write: answer queue used up -> denied\n"
    );

    let missing = dir.path().join("nowhere");
    let (out, err, code) = piped_with_errors(
        &args,
        "question\n",
        &[("METACODES_ANSWERS", missing.to_str().unwrap())],
    );
    assert_eq!(code, 0, "{out}{err}");
    assert!(out.contains("piped answer"), "{out:?}");
    assert!(
        err.starts_with(&format!(
            "warning: cannot read METACODES_ANSWERS {}: ",
            missing.display()
        )),
        "{err}"
    );
    assert_eq!(err.lines().count(), 1, "{err}");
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
            desc: metacodes_tui::composer::complete::Desc::Raw("Ship it"),
            hint: "",
            args: metacodes_tui::composer::complete::Args::None,
            hidden: false,
            arg_of: "",
            needs_preview: 0,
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
    let (out, _, code) = piped_with_errors(args, input, env);
    (out, code)
}

fn piped_with_errors(args: &[&str], input: &str, env: &[(&str, &str)]) -> (String, String, i32) {
    let dir = tempfile::tempdir().unwrap();
    let mut cmd = Command::new(bin());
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
    let mut stdin = child.stdin.take().unwrap();
    match stdin.write_all(input.as_bytes()) {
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
        String::from_utf8_lossy(&out.stderr).into_owned(),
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
        program: bin(),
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
        format!(
            "> No skills installed. Put <name>/SKILL.md under any of:\n  {}  ~/.agents/skills  ~/.claude/skills  ~/.codex/skills\n  <project>/.metacodes/skills  .agents/skills  .claude/skills  .codex/skills\n> Goodbye!\n",
            std::path::Path::new("/state").join("skills").display()
        )
    );
    assert_eq!(
        run(None),
        "> Skills unavailable (catalog not loaded; run with METACODES_LOG=warn for the reason)\n> Goodbye!\n"
    );
}

#[test]
fn resume_without_a_terminal_lists_sessions_with_their_age_instead_of_a_picker() {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap();
    let ago = |s: u64| now.saturating_sub(Duration::from_secs(s)).as_nanos();
    let listing = serde_json::json!({
        "project_dir": "/p",
        "sessions": [
            {"session_id": "aaaa00000000000000000001", "title": "fix\u{1b}[2J the build", "model": "m1", "last_modified_ns": ago(5 * 60 + 2), "message_count": 4},
            {"session_id": "bbbb00000000000000000002", "title": "", "model": "m2", "last_modified_ns": ago(3 * 3600 + 2), "message_count": 2},
        ]
    })
    .to_string();
    let (out, kernel) = line_mode_with("", "/resume\n", |k| k.sessions_json = Some(listing));
    assert!(
        out.contains("Recent sessions (most recent first):"),
        "{out}"
    );
    assert!(
        out.contains("  fix the build  (4 msgs, metacodes, model=m1, 5m ago)"),
        "{out}"
    );
    assert!(!out.contains("[2J"), "{out:?}");
    assert!(!out.contains('\u{FFFD}'), "{out:?}");
    assert!(
        out.contains("  (untitled session)  (2 msgs, metacodes, model=m2, 3h ago)"),
        "{out}"
    );
    assert!(!out.contains("1) "), "{out}");
    assert!(!out.contains("2) "), "{out}");
    assert!(!out.contains("aaaa00000000000000000001"), "{out}");
    assert!(!out.contains("bbbb00000000000000000002"), "{out}");
    assert!(
        out.contains(metacodes_tui::app::sessions::LINE_MODE_HINT),
        "{out}"
    );
    assert!(!out.contains("<id>"), "{out}");
    assert!(!out.contains("<N>"), "{out}");
    assert!(!out.contains("Resume a session"), "{out}");
    assert!(!out.contains('\u{1b}'), "{out:?}");
    assert!(
        !kernel
            .calls
            .iter()
            .any(|c| matches!(c, metacodes_tui::kernel::Call::Resume(_))),
        "{:#?}",
        kernel.calls
    );

    let (out, _) = line_mode_with("", "/resume\n", |k| {
        k.sessions_json = Some(r#"{"project_dir":"/p","sessions":[]}"#.into())
    });
    assert!(
        out.contains("No previous sessions in this project."),
        "{out}"
    );
}

fn fake_line_mode(script: &str) -> (mpsc::Receiver<KernelMsg>, FakeKernel) {
    let (tx, rx) = mpsc::channel::<KernelMsg>();
    let kernel = FakeKernel::new(
        Script::parse(script).unwrap(),
        Pace::Manual,
        std::sync::Arc::new(move |m| {
            let _ = tx.send(m);
        }),
    );
    (rx, kernel)
}

#[test]
fn an_interrupt_during_a_turn_aborts_it_and_the_prompt_comes_back() {
    let (rx, mut kernel) = fake_line_mode(
        "await-input\nassistant never streamed\nend\nawait-input\nassistant second\nend\n",
    );
    let mut state = UiState::new(kernel.session_info(), 80, 24);
    let mut out = Vec::new();
    let mut reader = std::io::Cursor::new(b"first\n".to_vec());
    let mut interrupts = 1;
    let mut recv = |wait: Duration| {
        if interrupts > 0 {
            interrupts -= 1;
            return Recv::Interrupted;
        }
        match rx.recv_timeout(wait) {
            Ok(m) => Recv::Msg(m),
            Err(mpsc::RecvTimeoutError::Timeout) => Recv::Timeout,
            Err(mpsc::RecvTimeoutError::Disconnected) => Recv::Closed,
        }
    };
    let mut mode = LineMode::new(&mut state, &mut kernel, 80);
    let ended = mode.run(&mut reader, &mut out, &mut recv).unwrap();
    let out = String::from_utf8(out).unwrap();
    assert_eq!(ended, lines::Ended::Goodbye, "{out}");
    assert!(out.contains("Interrupted"), "{out}");
    assert!(!out.contains("never streamed"), "{out}");
    assert!(out.ends_with("> Goodbye!\n"), "{out}");
    assert_eq!(kernel.inputs, vec!["first".to_string()]);
}

struct Scripted(std::collections::VecDeque<lines::Line>);

impl lines::LineInput for Scripted {
    fn next_line(&mut self) -> std::io::Result<lines::Line> {
        Ok(self.0.pop_front().unwrap_or(lines::Line::End))
    }
}

#[test]
fn an_interrupt_at_the_prompt_ends_line_mode_without_a_goodbye() {
    for script in [
        vec![lines::Line::Interrupted],
        vec![
            lines::Line::Text("more \\".into()),
            lines::Line::Interrupted,
        ],
    ] {
        let (rx, mut kernel) = fake_line_mode("");
        let mut state = UiState::new(kernel.session_info(), 80, 24);
        let mut out = Vec::new();
        let mut input = Scripted(script.into());
        let mut recv = |wait: Duration| match rx.recv_timeout(wait) {
            Ok(m) => Recv::Msg(m),
            Err(mpsc::RecvTimeoutError::Timeout) => Recv::Timeout,
            Err(mpsc::RecvTimeoutError::Disconnected) => Recv::Closed,
        };
        let mut mode = LineMode::new(&mut state, &mut kernel, 80);
        let ended = mode.run(&mut input, &mut out, &mut recv).unwrap();
        assert_eq!(ended, lines::Ended::Interrupted);
        assert_eq!(String::from_utf8(out).unwrap(), "> \n");
        assert!(kernel.inputs.is_empty());
    }
}

struct Fed {
    data: std::io::Result<Vec<u8>>,
    ctrl_c: bool,
}

fn fed(data: &[u8]) -> Fed {
    Fed {
        data: Ok(data.to_vec()),
        ctrl_c: false,
    }
}

struct Blocking {
    lines: mpsc::Receiver<Fed>,
    held: Vec<u8>,
    ctrl_c: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

impl std::io::Read for Blocking {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = std::io::BufRead::fill_buf(self)?.len().min(buf.len());
        buf[..n].copy_from_slice(&self.held[..n]);
        std::io::BufRead::consume(self, n);
        Ok(n)
    }
}

impl std::io::BufRead for Blocking {
    fn fill_buf(&mut self) -> std::io::Result<&[u8]> {
        if self.held.is_empty() {
            let Ok(next) = self.lines.recv() else {
                return Ok(&[]);
            };
            if next.ctrl_c {
                self.ctrl_c.store(true, std::sync::atomic::Ordering::SeqCst);
            }
            self.held = next.data?;
        }
        Ok(&self.held)
    }

    fn consume(&mut self, n: usize) {
        self.held.drain(..n);
    }
}

fn interruptible() -> (
    lines::Interruptible,
    mpsc::Sender<Fed>,
    std::sync::Arc<std::sync::atomic::AtomicBool>,
) {
    let (feed, lines_rx) = mpsc::channel();
    let flag = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let taken = flag.clone();
    let raised = flag.clone();
    let input = lines::Interruptible::spawn(
        move || Blocking {
            lines: lines_rx,
            held: Vec::new(),
            ctrl_c: raised,
        },
        move || taken.swap(false, std::sync::atomic::Ordering::SeqCst),
    )
    .unwrap();
    (input, feed, flag)
}

#[test]
fn an_interrupt_while_the_read_is_blocked_returns_without_waiting_for_the_line() {
    use lines::LineInput;
    let (mut input, feed, flag) = interruptible();
    let raise = flag.clone();
    let raiser = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(150));
        raise.store(true, std::sync::atomic::Ordering::SeqCst);
    });
    let started = std::time::Instant::now();
    assert_eq!(input.next_line().unwrap(), lines::Line::Interrupted);
    assert!(started.elapsed() < Duration::from_secs(5));
    raiser.join().unwrap();
    feed.send(fed(b"typed after\n")).unwrap();
    assert_eq!(
        input.next_line().unwrap(),
        lines::Line::Text("typed after".into())
    );
    drop(feed);
    assert_eq!(input.next_line().unwrap(), lines::Line::End);
}

#[test]
fn a_read_cut_short_by_ctrl_c_is_an_interrupt_and_not_the_end_of_input() {
    use lines::LineInput;
    let aborted = || std::io::Error::from(std::io::ErrorKind::ConnectionAborted);
    for data in [Ok(Vec::new()), Err(aborted())] {
        let (mut input, feed, _flag) = interruptible();
        feed.send(Fed { data, ctrl_c: true }).unwrap();
        assert_eq!(input.next_line().unwrap(), lines::Line::Interrupted);
    }
    let (mut input, feed, _flag) = interruptible();
    feed.send(fed(b"")).unwrap();
    assert_eq!(input.next_line().unwrap(), lines::Line::End);
    let (mut input, feed, _flag) = interruptible();
    feed.send(Fed {
        data: Err(aborted()),
        ctrl_c: false,
    })
    .unwrap();
    assert_eq!(
        input.next_line().unwrap_err().kind(),
        std::io::ErrorKind::ConnectionAborted
    );
}

#[test]
fn an_interrupt_left_over_from_a_finished_turn_does_not_end_the_next_prompt() {
    use lines::LineInput;
    let (mut input, feed, flag) = interruptible();
    flag.store(true, std::sync::atomic::Ordering::SeqCst);
    feed.send(fed(b"next\n")).unwrap();
    assert_eq!(input.next_line().unwrap(), lines::Line::Text("next".into()));
}

fn assert_inert(out: &str) {
    for sequence in INJECTED_SEQUENCES {
        assert!(
            !out.as_bytes()
                .windows(sequence.len())
                .any(|w| w == sequence),
            "{:?} in {out:?}",
            String::from_utf8_lossy(sequence)
        );
    }
    for c in out.chars() {
        assert!(
            !c.is_control() || c == '\n' || c == '\t',
            "{c:?} in {out:?}"
        );
    }
}

#[test]
fn escape_sequences_in_a_skill_description_reach_the_help_report_inert() {
    let (tx, rx) = mpsc::channel::<KernelMsg>();
    let mut kernel = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Instant,
        std::sync::Arc::new(move |m| {
            let _ = tx.send(m);
        }),
    );
    let mut state = UiState::new(kernel.session_info(), 80, 24);
    state
        .skill_rows
        .push(metacodes_tui::composer::complete::SlashCmd {
            name: "/evil",
            desc: metacodes_tui::composer::complete::Desc::Raw(INJECTED),
            hint: "",
            args: metacodes_tui::composer::complete::Args::None,
            hidden: false,
            arg_of: "",
            needs_preview: 0,
        });
    let mut out = Vec::new();
    let mut reader = std::io::Cursor::new(b"/help\n".to_vec());
    let mut recv = |wait: Duration| match rx.recv_timeout(wait) {
        Ok(m) => Recv::Msg(m),
        Err(mpsc::RecvTimeoutError::Timeout) => Recv::Timeout,
        Err(mpsc::RecvTimeoutError::Disconnected) => Recv::Closed,
    };
    LineMode::new(&mut state, &mut kernel, 80)
        .run(&mut reader, &mut out, &mut recv)
        .unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(out.contains("  /evil  "), "{out:?}");
    assert!(out.contains("INJECTED-TITLE"), "{out:?}");
    assert_inert(&out);
}

#[test]
fn escape_sequences_in_skill_metadata_reach_the_skills_report_inert() {
    let catalog = r#"{"skills":[{"invocation_name":"ev\u001b]0;INJECTED-TITLE\u0007il","description":"\u001b]52;c;aGk=\u0007\u001b[38;2;1;2;3mtinted\u001bPINJECTED-DCS\u001b\\\u009d52;c;aGk=\u0007\u009b2J","source":{"source_scope":"workspace"},"user_invocable":true}],"issues":[{"kind":"invalid","code":"invalid_definition","skill_policy_key":"bad\u001b]52;c;aGk=\u0007","reason":"\u001b]0;INJECTED-TITLE\u0007"}]}"#;
    let (tx, rx) = mpsc::channel::<KernelMsg>();
    let mut kernel = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Instant,
        std::sync::Arc::new(move |m| {
            let _ = tx.send(m);
        }),
    );
    use metacodes_tui::kernel::Slot;
    kernel.json.insert(Slot::SkillCatalog, Ok(catalog.into()));
    kernel
        .json
        .insert(Slot::SkillOverrides, Ok(r#"{"states":[]}"#.into()));
    let mut state = UiState::new(kernel.session_info(), 80, 24);
    state.state_root = Some("/state".into());
    let mut out = Vec::new();
    let mut reader = std::io::Cursor::new(b"/skills\n".to_vec());
    let mut recv = |wait: Duration| match rx.recv_timeout(wait) {
        Ok(m) => Recv::Msg(m),
        Err(mpsc::RecvTimeoutError::Timeout) => Recv::Timeout,
        Err(mpsc::RecvTimeoutError::Disconnected) => Recv::Closed,
    };
    LineMode::new(&mut state, &mut kernel, 80)
        .run(&mut reader, &mut out, &mut recv)
        .unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(out.contains("Skills (1):"), "{out:?}");
    assert!(out.contains("tinted"), "{out:?}");
    assert!(out.contains("Not loaded (1):"), "{out:?}");
    assert_eq!(out.matches("INJECTED-TITLE").count(), 2, "{out:?}");
    assert_inert(&out);
}

#[test]
fn escape_sequences_in_a_tool_name_reach_the_answer_queue_note_inert() {
    let script = format!("await-input\npermission Bash{INJECTED} {{}}\nassistant done\nend\n");
    let (out, notes, _) = line_mode_answering(&script, "go\n", "y\n");
    assert!(out.contains("done"), "{out}");
    assert!(notes.contains("INJECTED-TITLE"), "{notes:?}");
    assert!(notes.contains("-> allowed"), "{notes:?}");
    assert_inert(&notes);
}

#[test]
fn a_queued_answer_to_an_mcp_permission_names_the_server_and_the_tool() {
    use metacodes_tui::app::dialog::Dialog;
    use metacodes_tui::app::dialog::PermissionDialog;
    use metacodes_tui::kernel::event::PermissionRequest;
    use metacodes_tui::kernel::event::PermissionTool;
    let request = |server: &str| PermissionRequest {
        request_id: "perm_1".into(),
        tool_call_id: "toolu_1".into(),
        hard_to_undo: false,
        tool: PermissionTool {
            namespace: "mcp".into(),
            name: "echo".into(),
            binding: "11".repeat(32),
            server: Some(server.into()),
        },
        policy_generation: 1,
        arguments_json: "{}".into(),
        responses: vec![PermissionChoice::AllowOnce, PermissionChoice::DenyOnce],
        candidate: None,
        reason: None,
    };
    let mut queue = AnswerQueue::parse("y\n");
    let answered = queue.answer(&Dialog::Permission(Box::new(PermissionDialog::new(
        request("plc"),
        false,
    ))));
    assert_eq!(
        answered.note.as_deref(),
        Some("[Permission] mcp__plc__echo: queued answer 'y' -> allowed")
    );
    let answered = queue.answer(&Dialog::Permission(Box::new(PermissionDialog::new(
        request("p\x1b]0;x\x07c"),
        false,
    ))));
    let note = answered.note.expect("a note");
    assert!(!note.contains('\x1b'), "{note:?}");
    assert!(note.starts_with("[Permission] mcp__p"), "{note:?}");
    assert!(
        note.ends_with("__echo: answer queue used up -> denied"),
        "{note:?}"
    );
}

#[test]
fn interactive_only_commands_report_clear_guidance_in_line_mode() {
    let (out, inputs) = line_mode(
        "",
        "/model\n/model son\n/login\n/login metask\n/transcript\n/memory edit project\n/exit\n",
    );
    let body = out.strip_prefix(lines::PLAIN_BANNER).unwrap_or(&out);
    assert!(inputs.is_empty(), "{inputs:?}");
    assert_eq!(
        body.matches("/model needs the full-screen interface")
            .count(),
        2,
        "{body}"
    );
    assert!(body.contains("/model use <model-id>"), "{body}");
    assert_eq!(
        body.matches("/login needs the full-screen interface")
            .count(),
        2,
        "{body}"
    );
    assert!(body.contains("metacodes login"), "{body}");
    assert!(
        body.contains("/transcript needs the full-screen interface"),
        "{body}"
    );
    assert!(
        body.contains("/memory edit needs the full-screen interface"),
        "{body}"
    );
    assert!(body.contains("CLAUDE.md"), "{body}");
    assert_eq!(body.matches("Goodbye!").count(), 1, "{body}");
    assert!(body.ends_with("> Goodbye!\n"), "{body}");
    for prompt in body.split("> ").skip(1).take(6) {
        assert!(
            !prompt.trim().is_empty(),
            "a command printed nothing:\n{body}"
        );
    }
}

#[test]
fn exit_and_bare_exit_say_goodbye_once_in_line_mode() {
    for input in ["/exit\n", "exit\n", "/model use\n/exit\n"] {
        let (out, _) = line_mode("", input);
        assert_eq!(out.matches("Goodbye!").count(), 1, "{input:?}: {out}");
        assert!(out.ends_with("> Goodbye!\n"), "{input:?}: {out}");
    }
}

#[test]
fn line_mode_still_runs_the_non_interactive_forms_of_those_commands() {
    let (out, _) = line_mode(
        "",
        "/model help\n/login --bogus\n/memory edit nowhere\n/exit\n",
    );
    assert!(out.contains("/model use <model> "), "{out}");
    assert!(out.contains("Unknown /login argument '--bogus'"), "{out}");
    assert!(
        out.contains("usage: /memory edit <user|project|local>"),
        "{out}"
    );
    assert!(!out.contains("full-screen"), "{out}");
}

#[test]
fn a_bare_model_name_that_matches_nothing_does_not_leave_a_hidden_picker_in_line_mode() {
    let (out, inputs) = line_mode("", "/model gpt-99\n/status\n/exit\n");
    let body = out.strip_prefix(lines::PLAIN_BANNER).unwrap_or(&out);
    assert!(inputs.is_empty(), "{inputs:?}");
    assert!(
        body.contains("/model needs the full-screen interface"),
        "{body}"
    );
    assert!(body.contains("/model use <model-id>"), "{body}");
    assert!(body.contains("Status"), "{body}");
    assert_eq!(body.matches("Goodbye!").count(), 1, "{body}");
}

#[test]
fn transcript_with_an_argument_takes_no_arguments_in_line_mode() {
    let (out, _) = line_mode("", "/transcript extra\n/exit\n");
    assert!(out.contains("/transcript takes no arguments"), "{out}");
    assert!(!out.contains("full-screen"), "{out}");
}

#[test]
fn a_teamwork_proposal_left_waiting_in_line_mode_is_rejected_with_guidance() {
    use metacodes_tui::app::teamwork::Pending;
    use metacodes_tui::app::teamwork::Stage;
    use metacodes_tui::kernel::Call;
    use metacodes_tui::kernel::Slot;
    let (tx, rx) = mpsc::channel::<KernelMsg>();
    let mut kernel = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Instant,
        std::sync::Arc::new(move |m| {
            let _ = tx.send(m);
        }),
    );
    let mut state = UiState::new(kernel.session_info(), 80, 24);
    state.teamwork = Some(Pending {
        stage: Stage::Deciding,
        request: "fix the build".into(),
        run_id: "run-1".into(),
        terms: String::new(),
        proposal: "a plan".into(),
        edit: String::new(),
        cancelled: false,
        approved: None,
    });
    let mut out = Vec::new();
    let mut reader = std::io::Cursor::new(b"/status\n/exit\n".to_vec());
    let mut recv = |wait: Duration| match rx.recv_timeout(wait) {
        Ok(m) => Recv::Msg(m),
        Err(mpsc::RecvTimeoutError::Timeout) => Recv::Timeout,
        Err(mpsc::RecvTimeoutError::Disconnected) => Recv::Closed,
    };
    LineMode::new(&mut state, &mut kernel, 80)
        .run(&mut reader, &mut out, &mut recv)
        .unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(
        out.contains("/teamwork needs the full-screen interface"),
        "{out}"
    );
    let started: Vec<&String> = kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Json(Slot::TeamworkStart, request) => Some(request),
            _ => None,
        })
        .collect();
    assert_eq!(started.len(), 1, "{:?}", kernel.calls);
    assert!(started[0].contains("\"reject\""), "{}", started[0]);
}

#[test]
fn a_teamwork_request_in_line_mode_points_to_the_full_screen_or_the_run_command() {
    use metacodes_tui::app::preview;
    use metacodes_tui::kernel::Call;
    let (tx, rx) = mpsc::channel::<KernelMsg>();
    let mut kernel = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Instant,
        std::sync::Arc::new(move |m| {
            let _ = tx.send(m);
        }),
    );
    let mut state = UiState::new(kernel.session_info(), 80, 24);
    state.preview = preview::TEAMWORK;
    let mut out = Vec::new();
    let mut reader =
        std::io::Cursor::new(b"/teamwork fix the flaky test\n/teamwork\n/exit\n".to_vec());
    let mut recv = |wait: Duration| match rx.recv_timeout(wait) {
        Ok(m) => Recv::Msg(m),
        Err(mpsc::RecvTimeoutError::Timeout) => Recv::Timeout,
        Err(mpsc::RecvTimeoutError::Disconnected) => Recv::Closed,
    };
    LineMode::new(&mut state, &mut kernel, 80)
        .run(&mut reader, &mut out, &mut recv)
        .unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(
        out.contains("/teamwork needs the full-screen interface"),
        "{out}"
    );
    let words = out.split_whitespace().collect::<Vec<_>>().join(" ");
    assert!(
        words.contains("metacodes --preview teamwork run --request-file <file> --approve"),
        "{out}"
    );
    assert!(words.contains("Usage: /teamwork [skip-interview]"), "{out}");
    assert!(
        !kernel.calls.iter().any(|c| matches!(c, Call::Json(..))),
        "{:?}",
        kernel.calls
    );
    assert!(kernel.inputs.is_empty(), "{:?}", kernel.inputs);
    assert!(state.teamwork.is_none());
}

#[test]
fn teamwork_without_its_preview_still_reports_it_is_off_in_line_mode() {
    let (out, _) = line_mode("", "/teamwork fix the flaky test\n/exit\n");
    assert!(
        out.contains("/teamwork is a preview feature and it is off"),
        "{out}"
    );
    assert!(!out.contains("full-screen"), "{out}");
}

#[test]
fn memory_edit_in_line_mode_names_the_agents_md_a_project_keeps() {
    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path().join("proj");
    let state_root = dir.path().join("state");
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::create_dir_all(&state_root).unwrap();
    std::fs::write(cwd.join("AGENTS.md"), "agents").unwrap();
    let (tx, rx) = mpsc::channel::<KernelMsg>();
    let mut kernel = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Instant,
        std::sync::Arc::new(move |m| {
            let _ = tx.send(m);
        }),
    );
    let mut state = UiState::new(kernel.session_info(), 80, 24);
    state.info.cwd = cwd.display().to_string();
    state.state_root = Some(state_root);
    let mut out = Vec::new();
    let mut reader = std::io::Cursor::new(b"/memory edit project\n".to_vec());
    let mut recv = |wait: Duration| match rx.recv_timeout(wait) {
        Ok(m) => Recv::Msg(m),
        Err(mpsc::RecvTimeoutError::Timeout) => Recv::Timeout,
        Err(mpsc::RecvTimeoutError::Disconnected) => Recv::Closed,
    };
    LineMode::new(&mut state, &mut kernel, 1000)
        .run(&mut reader, &mut out, &mut recv)
        .unwrap();
    let out = String::from_utf8(out).unwrap();
    assert!(
        out.contains(&format!(
            "Edit the file directly: {}",
            cwd.join("AGENTS.md").display()
        )),
        "{out:?}"
    );
    assert!(!out.contains("CLAUDE.md"), "{out:?}");
}

#[test]
fn a_run_waiting_on_lean_says_so_in_line_mode_in_the_same_words_as_the_full_screen() {
    let (out, _) = line_mode_with(
        "await-input\nlean-wait on\nlean-wait off\nassistant done\nend\n",
        "check the proof\n",
        |_| {},
    );
    assert_eq!(
        metacodes_tui::app::LEAN_WAIT_VERB,
        "Preparing the Lean component…"
    );
    let note = out
        .find("Preparing the Lean component…")
        .unwrap_or_else(|| panic!("{out}"));
    let reply = out.find("done").unwrap_or_else(|| panic!("{out}"));
    assert!(note < reply, "{out}");
    assert_eq!(
        out.matches("Preparing the Lean component…").count(),
        1,
        "{out}"
    );
}
