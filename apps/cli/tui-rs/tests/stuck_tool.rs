mod common;

use std::time::Duration;
use std::time::Instant;

use common::*;
#[cfg(unix)]
use metacodes_tui::app::attach::EXIT_WAIT;

const STUCK: &str = "pace instant\nawait-input\ntool Read {\"file_path\":\"notes.txt\"}\nstuck\n";
const STOPPING: &str = "Stopping… Read has not responded yet";
const FORCE_HINT: &str = "This turn is not saved yet.";
const EXIT_HELD: &str = "Exits after this reply. Run /exit again to stop it now.";
const AT_RISK: &str = "Warning: this turn may not have been saved in the session.";
const MARGIN: Duration = Duration::from_millis(1500);
const STUCK_AFTER: Duration = Duration::from_secs(3);

fn has(s: &Session, needle: &str) -> bool {
    s.lines().iter().any(|l| l.contains(needle))
}

fn types(s: &mut Session, text: &str) {
    s.send(text.as_bytes());
    s.wait_for("the draft", |s| s.draft_lines().concat().ends_with(text));
    s.settle(Duration::from_millis(250));
    s.send(ENTER);
}

fn stuck_in_a_tool(extra: &str) -> Session {
    let (spec, dir) = Spawn::demo(&format!("{extra}{STUCK}"), 100, 30);
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    types(&mut s, "read my notes");
    s.wait_for("the tool card", |s| {
        has(s, "Read") && s.status().contains("generating")
    });
    s.settle(Duration::from_millis(200));
    s
}

fn left_the_screen(s: &Session) {
    assert!(!s.screen().alternate_screen(), "{}", s.dump());
    #[cfg(unix)]
    if let Some(lflag) = s.termios_lflag() {
        assert_ne!(lflag & libc::ICANON, 0, "cooked again\n{}", s.dump());
        assert_ne!(lflag & libc::ECHO, 0, "echo again\n{}", s.dump());
    }
}

fn after_esc(s: &mut Session) {
    s.send(b"\x1b");
    s.wait_for("the stopping notice", |s| has(s, STOPPING));
}

fn until_stuck_is_said(s: &mut Session, since: Instant) {
    s.wait_for("the way out", |s| has(s, "ctrl+c to quit"));
    assert!(since.elapsed() >= STUCK_AFTER, "{:?}", since.elapsed());
}

#[test]
fn esc_says_at_once_that_the_tool_has_not_stopped_and_what_is_typed_stays_in_the_box() {
    let mut s = stuck_in_a_tool("");
    let pressed = Instant::now();
    after_esc(&mut s);
    assert!(pressed.elapsed() < Duration::from_secs(1), "{}", s.dump());
    assert!(!has(&s, "esc to interrupt"), "{}", s.dump());
    types(&mut s, "and then summarize");
    s.settle(Duration::from_millis(300));
    assert_eq!(
        s.draft_lines().concat(),
        "and then summarize",
        "{}",
        s.dump()
    );
    assert!(s.status().contains("generating"), "{}", s.dump());
    s.send(b"\x1b");
    s.settle(Duration::from_millis(300));
    assert_eq!(
        s.draft_lines().concat(),
        "and then summarize",
        "{}",
        s.dump()
    );
    assert!(has(&s, STOPPING), "{}", s.dump());
    until_stuck_is_said(&mut s, pressed);
    assert_eq!(
        s.draft_lines().concat(),
        "and then summarize",
        "{}",
        s.dump()
    );
    assert!(s.is_running(), "{}", s.dump());
}

fn quickly(s: &mut Session, what: &str, f: impl Fn(&Session) -> bool) {
    let asked = Instant::now();
    s.wait_for(what, f);
    assert!(
        asked.elapsed() < Duration::from_secs(1),
        "{what} after {:?}",
        asked.elapsed()
    );
}

fn forced_out(s: &mut Session, press: &dyn Fn(&mut Session), again: &str) {
    press(s);
    let first = Instant::now();
    quickly(s, "the stopping notice", |s| has(s, STOPPING));
    press(s);
    s.settle(Duration::from_millis(300));
    assert!(s.is_running(), "{}", s.dump());
    assert!(!has(s, FORCE_HINT), "{}", s.dump());
    until_stuck_is_said(s, first);
    press(s);
    let warning = format!("{FORCE_HINT} {again} to force quit");
    quickly(s, "the warning", |s| has(s, &warning));
    assert!(s.is_running(), "{}", s.dump());
    let forced = Instant::now();
    press(s);
    assert_eq!(s.wait_exit(), 0, "{}", s.dump());
    assert!(forced.elapsed() < MARGIN, "{:?}", forced.elapsed());
    left_the_screen(s);
    assert!(has(s, AT_RISK), "{}", s.dump());
}

#[test]
fn a_second_exit_during_a_stuck_tool_cancels_then_warns_then_forces_the_exit() {
    let mut s = stuck_in_a_tool("");
    types(&mut s, "/exit");
    quickly(&mut s, "the held exit", |s| has(s, EXIT_HELD));
    assert!(
        has(&s, "/exit will run when this reply finishes"),
        "{}",
        s.dump()
    );
    assert!(!has(&s, STOPPING), "{}", s.dump());
    let presses = std::cell::Cell::new(0);
    let exit = |s: &mut Session| {
        let n = presses.get();
        presses.set(n + 1);
        types(s, if n % 2 == 0 { "exit" } else { "/exit" });
    };
    forced_out(&mut s, &exit, "Run /exit again");
}

#[test]
fn one_exit_during_a_reply_leaves_after_the_reply_is_saved() {
    let (mut spec, dir) = Spawn::demo(
        "sharing\nawait-input\nassistant working\nassistant all done\nend\n",
        100,
        30,
    );
    let log = dir.path().join("console.log");
    spec.env.push((
        "METACODES_TUI_DEBUG_CONSOLE".into(),
        log.display().to_string(),
    ));
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    types(&mut s, "go");
    s.wait_for("the run", |s| s.status().contains("generating"));
    s.send(F12);
    s.wait_for("the reply", |s| has(s, "working"));
    types(&mut s, "/exit");
    quickly(&mut s, "the held exit", |s| has(s, EXIT_HELD));
    s.settle(Duration::from_millis(500));
    assert!(s.is_running(), "{}", s.dump());
    assert!(!has(&s, STOPPING), "{}", s.dump());
    s.send(F12);
    s.wait_for("the rest of the reply", |s| has(s, "all done"));
    assert!(s.is_running(), "{}", s.dump());
    let ended = Instant::now();
    s.send(F12);
    assert_eq!(s.wait_exit(), 0, "{}", s.dump());
    assert!(ended.elapsed() < MARGIN, "{:?}", ended.elapsed());
    left_the_screen(&s);
    assert!(has(&s, "all done"), "{}", s.dump());
    assert!(!has(&s, AT_RISK), "{}", s.dump());
    let log = std::fs::read_to_string(log).expect("console log");
    assert!(
        !log.contains("left before the session was settled"),
        "{log}"
    );
}

#[cfg(unix)]
#[test]
fn ctrl_c_during_a_stuck_tool_cancels_then_warns_then_forces_the_exit() {
    let mut s = stuck_in_a_tool("");
    s.send(b"half a thought");
    s.wait_for("the draft", |s| {
        s.draft_lines().concat() == "half a thought"
    });
    let ctrl_c = |s: &mut Session| s.send(CTRL_C);
    ctrl_c(&mut s);
    let first = Instant::now();
    s.wait_for("the stopping notice", |s| has(s, STOPPING));
    s.send(b"kept");
    s.wait_for("the draft", |s| s.draft_lines().concat() == "kept");
    ctrl_c(&mut s);
    s.settle(Duration::from_millis(300));
    assert_eq!(s.draft_lines().concat(), "kept", "{}", s.dump());
    until_stuck_is_said(&mut s, first);
    ctrl_c(&mut s);
    s.wait_for("the warning", |s| {
        has(
            s,
            "This turn is not saved yet. Press Ctrl-C again to force quit",
        )
    });
    assert_eq!(s.draft_lines().concat(), "kept", "{}", s.dump());
    ctrl_c(&mut s);
    assert_eq!(s.wait_exit(), 0, "{}", s.dump());
    left_the_screen(&s);
}

#[cfg(unix)]
#[test]
fn ctrl_d_during_a_stuck_tool_cancels_then_warns_then_forces_the_exit() {
    let mut s = stuck_in_a_tool("");
    let ctrl_d = |s: &mut Session| s.send(b"\x04");
    forced_out(&mut s, &ctrl_d, "Press Ctrl-D again");
}

#[cfg(unix)]
fn ended_while_stuck(signal: libc::c_int, name: &str, extra: &str) {
    let mut s = stuck_in_a_tool(extra);
    let sent = Instant::now();
    s.signal(signal);
    let (_, died_of) = s.wait_end();
    let took = sent.elapsed();
    assert!(took >= EXIT_WAIT - MARGIN, "left after {took:?}");
    assert!(took < EXIT_WAIT + MARGIN, "left after {took:?}");
    assert!(died_of.unwrap_or_default().contains(name), "{}", s.dump());
    left_the_screen(&s);
}

#[cfg(unix)]
#[test]
fn a_termination_or_a_closed_window_during_a_stuck_tool_ends_within_the_exit_limit() {
    for extra in ["", "sharing\n"] {
        ended_while_stuck(libc::SIGTERM, "Terminated", extra);
        ended_while_stuck(libc::SIGHUP, "Hangup", extra);
    }
}

#[cfg(unix)]
#[test]
fn an_interrupt_from_outside_restores_the_terminal() {
    ended_while_stuck(libc::SIGINT, "Interrupt", "");
    let (spec, dir) = Spawn::demo("await-input\nassistant hello\nend\n", 100, 30);
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    let sent = Instant::now();
    s.signal(libc::SIGINT);
    let (_, died_of) = s.wait_end();
    assert!(sent.elapsed() < MARGIN, "{:?}", sent.elapsed());
    assert!(
        died_of.unwrap_or_default().contains("Interrupt"),
        "{}",
        s.dump()
    );
    left_the_screen(&s);
}

#[cfg(unix)]
#[test]
fn a_termination_after_esc_still_ends_within_the_exit_limit() {
    let mut s = stuck_in_a_tool("");
    after_esc(&mut s);
    let sent = Instant::now();
    s.signal(libc::SIGTERM);
    let (_, died_of) = s.wait_end();
    assert!(sent.elapsed() < EXIT_WAIT + MARGIN, "{:?}", sent.elapsed());
    assert!(
        died_of.unwrap_or_default().contains("Terminated"),
        "{}",
        s.dump()
    );
    left_the_screen(&s);
}

#[cfg(windows)]
#[test]
fn a_closed_console_during_a_stuck_tool_ends_within_its_limit() {
    let mut s = stuck_in_a_tool("");
    let closed = Instant::now();
    s.close_window();
    s.wait_end();
    assert!(
        closed.elapsed() < metacodes_tui::app::attach::CLOSED_WINDOW_WAIT + MARGIN,
        "{:?}",
        closed.elapsed()
    );
}
