mod common;

use std::time::Duration;

use common::*;
use metacodes_tui::term::newline::NEWLINE_ENV;

#[cfg(not(windows))]
fn alt_enter() -> Vec<u8> {
    b"\x1b\r".to_vec()
}

#[cfg(windows)]
fn alt_enter() -> Vec<u8> {
    key_records(&[
        "18;56;0;1;2;1",
        "13;28;13;1;2;1",
        "13;28;13;0;2;1",
        "18;56;0;0;0;1",
    ])
}

#[cfg(not(windows))]
fn shift_enter() -> Vec<u8> {
    b"\x1b[13;2u".to_vec()
}

#[cfg(windows)]
fn shift_enter() -> Vec<u8> {
    key_records(&[
        "16;42;0;1;16;1",
        "13;28;13;1;16;1",
        "13;28;13;0;16;1",
        "16;42;0;0;0;1",
    ])
}
const KITTY_PUSH: &[u8] = b"\x1b[>1u";
const SETUP_AVAILABLE: &str = "ctrl + j for newline · /terminal-setup makes shift + ⏎ work here";

struct Launch<'a> {
    handed: Option<&'a str>,
    env: Vec<(&'a str, String)>,
    answers: Answers,
    #[cfg(unix)]
    cli: Option<&'a str>,
}

fn apple_terminal(handed: Option<&str>) -> Launch<'_> {
    Launch {
        handed,
        env: vec![("TERM_PROGRAM", "Apple_Terminal".into())],
        answers: Answers::default(),
        #[cfg(unix)]
        cli: None,
    }
}

fn launch(launch: Launch<'_>) -> Session {
    let (mut spec, dir) = Spawn::demo("await-input\nassistant hello\nend\n", 100, 24);
    let state = dir.path().join("state");
    std::fs::create_dir_all(&state).unwrap();
    spec.args.push("--state-dir".into());
    spec.args.push(state.to_string_lossy().into_owned());
    spec.answers = launch.answers;
    if let Some(handed) = launch.handed {
        spec.env.push((NEWLINE_ENV.into(), handed.into()));
    }
    #[cfg(unix)]
    if let Some(body) = launch.cli {
        let path = dir.path().join("fake-metacodes");
        runnable::script(&path, body);
        spec.env.push((
            metacodes_tui::kernel::CLI_BIN_ENV.into(),
            path.to_string_lossy().into_owned(),
        ));
    }
    for (name, value) in launch.env {
        spec.env.push((name.into(), value));
    }
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.first_frame_at.is_some());
    s.wait_for("placeholder", |s| s.draft_lines() == [""]);
    s
}

fn newline_lines(s: &Session) -> Vec<String> {
    s.lines()
        .iter()
        .filter(|l| l.contains("for newline"))
        .map(|l| l.trim().to_string())
        .collect()
}

fn wait_for_draft(s: &mut Session, want: &[&str]) {
    let want: Vec<String> = want.iter().map(|l| l.to_string()).collect();
    s.wait_for("draft", move |s| s.draft_lines() == want);
}

fn two_line_draft(s: &mut Session) {
    s.send(b"a");
    wait_for_draft(s, &["a"]);
    s.send(&alt_enter());
    wait_for_draft(s, &["a", ""]);
}

fn submit(s: &mut Session, line: &str) {
    s.send(line.as_bytes());
    s.settle(Duration::from_millis(60));
    s.send(ENTER);
}

fn screen_has(s: &Session, needle: &str) -> bool {
    s.lines().iter().any(|l| l.contains(needle))
}

fn quit(s: &mut Session) {
    for _ in 0..4 {
        s.send(CTRL_C);
        s.settle(Duration::from_millis(60));
        if s.try_wait_for(Duration::from_millis(100), |s| {
            s.count(b"\x1b[?1049l") >= s.count(b"\x1b[?1049h")
        }) {
            break;
        }
    }
    s.wait_exit();
}

#[test]
fn the_footer_and_the_line_above_the_box_follow_the_handed_newline_state() {
    for (handed, above, footer) in [
        (
            Some("ctrl-j:setup-available"),
            Some(SETUP_AVAILABLE),
            "ctrl + j for newline",
        ),
        (
            Some("ctrl-j:restart-terminal"),
            Some(
                "ctrl + j for newline · shift + ⏎ works after you quit Terminal (⌘Q) and reopen it",
            ),
            "ctrl + j for newline",
        ),
        (
            Some("backslash:vscode-remote"),
            Some(
                "\\ + ⏎ for newline · shift + ⏎ needs a key binding on your local machine: /terminal-setup",
            ),
            "\\ + ⏎ for newline",
        ),
        (
            Some("ctrl-j:tmux"),
            Some("ctrl + j for newline · shift + ⏎ needs \"set -s extended-keys on\" in tmux"),
            "ctrl + j for newline",
        ),
        (
            Some("ctrl-j"),
            Some("ctrl + j for newline"),
            "ctrl + j for newline",
        ),
        (
            Some("backslash"),
            Some("\\ + ⏎ for newline"),
            "\\ + ⏎ for newline",
        ),
        (Some("shift-enter"), None, "shift + ⏎ for newline"),
        (None, None, "\\ + ⏎ for newline"),
    ] {
        let mut s = launch(apple_terminal(handed));
        assert_eq!(s.count(KITTY_PUSH), 0, "{handed:?}");
        let above: Vec<String> = above.iter().map(|l| l.to_string()).collect();
        assert_eq!(newline_lines(&s), above, "{handed:?}\n{}", s.dump());
        two_line_draft(&mut s);
        assert_eq!(
            s.footer().trim().split("  ").next().unwrap(),
            footer,
            "{handed:?}\n{}",
            s.dump()
        );
        quit(&mut s);
    }
}

#[test]
fn the_line_above_the_box_leaves_with_the_first_message() {
    let mut s = launch(apple_terminal(Some("ctrl-j:setup-available")));
    assert_eq!(newline_lines(&s), [SETUP_AVAILABLE]);
    submit(&mut s, "hi");
    s.wait_for("user echo", |s| screen_has(s, "❯ hi"));
    s.wait_for("no line", |s| newline_lines(s).is_empty());
    s.wait_for("generating", |s| s.status().contains("generating"));
    s.send(F12);
    s.wait_for("reply", |s| screen_has(s, "⏺ hello"));
    s.send(F12);
    s.wait_for("input again", |s| s.status().contains("input"));
    assert_eq!(newline_lines(&s), Vec::<String>::new(), "{}", s.dump());
    quit(&mut s);
}

#[test]
fn a_shift_enter_that_arrives_without_the_keyboard_protocol_moves_the_footer() {
    let mut s = launch(Launch {
        handed: Some("ctrl-j"),
        env: Vec::new(),
        answers: Answers {
            kitty: false,
            da1: true,
        },
        #[cfg(unix)]
        cli: None,
    });
    assert_eq!(s.count(KITTY_PUSH), 0, "the keyboard protocol stays off");
    two_line_draft(&mut s);
    assert_eq!(
        s.footer().trim().split("  ").next().unwrap(),
        "ctrl + j for newline",
        "{}",
        s.dump()
    );
    assert_eq!(newline_lines(&s).len(), 2, "{}", s.dump());
    s.send(&alt_enter());
    wait_for_draft(&mut s, &["a", "", ""]);
    assert_eq!(
        s.footer().trim().split("  ").next().unwrap(),
        "ctrl + j for newline",
        "{}",
        s.dump()
    );
    s.send(&shift_enter());
    wait_for_draft(&mut s, &["a", "", "", ""]);
    s.wait_for("footer", |s| {
        s.footer().trim().split("  ").next().unwrap() == "shift + ⏎ for newline"
    });
    assert!(
        newline_lines(&s)
            .iter()
            .all(|l| l.split("  ").next().unwrap() == "shift + ⏎ for newline")
            && newline_lines(&s).len() == 1,
        "{}",
        s.dump()
    );
    assert!(s.status().contains("input"), "{}", s.status());
    assert!(
        !s.transcript_rows().iter().any(|l| l.starts_with("❯ ")),
        "nothing was sent\n{}",
        s.dump()
    );
    quit(&mut s);
}

#[cfg(unix)]
#[test]
fn terminal_setup_moves_the_footer_as_soon_as_the_binding_works() {
    let mut s = launch(Launch {
        handed: Some("ctrl-j:setup-available"),
        env: vec![("TERM_PROGRAM", "vscode".into())],
        answers: Answers::default(),
        cli: Some(concat!(
            "if [ \"$2\" = \"--newline-state\" ]; then\n",
            "  if [ -e \"$0.bound\" ]; then echo shift-enter; else echo ctrl-j:setup-available; fi\n",
            "  exit 0\n",
            "fi\n",
            "echo \"handed on: ${METACODES_TUI_NEWLINE-nothing}\"\n",
            "if [ \"$2\" = \"--dry-run\" ]; then echo 'would bind the key'; exit 0; fi\n",
            ": > \"$0.bound\"\n",
            "echo 'the key is bound'\n",
        )),
    });
    assert_eq!(s.count(KITTY_PUSH), 0);
    assert_eq!(newline_lines(&s), [SETUP_AVAILABLE]);
    submit(&mut s, "/terminal-setup status");
    s.wait_for("status report", |s| screen_has(s, "would bind the key"));
    assert!(screen_has(&s, "handed on: nothing"), "{}", s.dump());
    s.wait_for("draft cleared", |s| s.draft_lines() == [""]);
    assert_eq!(newline_lines(&s), [SETUP_AVAILABLE], "{}", s.dump());
    submit(&mut s, "/terminal-setup");
    s.wait_for("setup report", |s| screen_has(s, "the key is bound"));
    s.wait_for("no line", |s| newline_lines(s).is_empty());
    two_line_draft(&mut s);
    assert_eq!(
        s.footer().trim().split("  ").next().unwrap(),
        "shift + ⏎ for newline",
        "{}",
        s.dump()
    );
    quit(&mut s);
}
