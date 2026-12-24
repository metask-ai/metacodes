mod common;

use std::time::Duration;

use common::*;

const HELD: &str = "sharing
exit-unsaved
sessions {\"project_dir\":\"/p\",\"sessions\":[{\"session_id\":\"bbbb00000000000000000002\",\"title\":\"their work\",\"message_count\":1,\"last_modified_ns\":5}]}
held-session bbbb00000000000000000002 metawork what they asked
await-input
assistant hello
end
";

fn has(s: &Session, needle: &str) -> bool {
    s.lines().iter().any(|l| l.contains(needle))
}

fn types(s: &mut Session, text: &str) {
    s.send(text.as_bytes());
    s.wait_for("the draft", |s| s.draft_lines().concat().ends_with(text));
    s.settle(Duration::from_millis(250));
    s.send(ENTER);
}

fn ctrl_c_until_it_leaves(s: &mut Session) {
    s.send(CTRL_C);
    let until = std::time::Instant::now() + Duration::from_secs(2);
    while cfg!(windows) && s.is_running() && std::time::Instant::now() < until {
        s.settle(Duration::from_millis(300));
        s.try_send(CTRL_C);
    }
}

#[test]
fn a_held_session_is_read_in_a_real_terminal_and_the_tab_says_so() {
    let (spec, dir) = Spawn::demo(HELD, 100, 30);
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    types(&mut s, "/resume");
    s.wait_for("the marked row", |s| has(s, "○ open in MetaWork"));
    s.send(ENTER);
    s.wait_for("the card", |s| has(s, "○ In use in MetaWork"));
    s.wait_for("what they asked", |s| has(s, "❯ what they asked"));
    s.wait_for("the marked tab", |s| s.count(b"\x1b]0;[read-only] ") == 1);
    s.settle(Duration::from_millis(500));
    s.send(b"x");
    s.wait_for("the refusal", |s| {
        has(s, "Read-only: in use in MetaWork. Continue here first.")
    });
    s.send(b"\x1b");
    s.wait_for("a new session", |s| has(s, PLACEHOLDER));
    types(&mut s, "/exit");
    assert_eq!(s.wait_exit(), 0, "{}", s.dump());
}

#[test]
fn an_unshared_last_turn_is_reported_after_leaving_and_the_exit_code_stays_zero() {
    let (mut spec, dir) = Spawn::demo(HELD, 100, 30);
    let log = dir.path().join("console.log");
    spec.env.push((
        "METACODES_TUI_DEBUG_CONSOLE".into(),
        log.display().to_string(),
    ));
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    types(&mut s, "/exit");
    assert_eq!(s.wait_exit(), 0, "{}", s.dump());
    for told in [
        "Warning: the last turn could not be saved to the shared session folder.",
        "Other apps will not see it. (share_copy_unsaved)",
    ] {
        s.wait_for(told, |s| has(s, told));
    }
    let log = std::fs::read_to_string(log).expect("console log");
    assert!(
        log.contains("the last turn was not saved to the shared session folder"),
        "{log}"
    );
}

#[test]
fn another_ctrl_c_leaves_at_once_while_the_session_is_still_settling() {
    let (spec, dir) = Spawn::demo("sharing\nexit-hangs\nawait-input\nend\n", 100, 30);
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    types(&mut s, "/exit");
    s.wait_for("what the exit waits for", |s| {
        has(s, "Saving before exit… · ctrl+c exit now")
    });
    let asked = std::time::Instant::now();
    ctrl_c_until_it_leaves(&mut s);
    assert_eq!(s.wait_exit(), 0, "{}", s.dump());
    assert!(asked.elapsed() < Duration::from_secs(2));
}

#[test]
fn a_session_that_does_not_settle_holds_the_exit_for_five_seconds_at_most() {
    let (spec, dir) = Spawn::demo("sharing\nexit-hangs\nawait-input\nend\n", 100, 30);
    let mut s = Session::start(spec, dir);
    s.wait_for("first frame", |s| s.status().contains("input"));
    types(&mut s, "/exit");
    let asked = std::time::Instant::now();
    while s.is_running() && asked.elapsed() < Duration::from_secs(10) {
        s.settle(Duration::from_millis(100));
    }
    let waited = asked.elapsed();
    let over = !s.is_running();
    assert!(over, "{}", s.dump());
    assert!(waited >= Duration::from_secs(4), "{}", s.dump());
    assert_eq!(s.wait_exit(), 0, "{}", s.dump());
}

mod closed_mid_reply {
    use super::*;

    const AT_RISK: &str = "Warning: this turn may not have been saved in the session.";

    fn replying(exit: &str) -> (Session, std::path::PathBuf) {
        let script = format!("sharing\n{exit}\nawait-input\nassistant working\n");
        let (mut spec, dir) = Spawn::demo(&script, 100, 30);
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
        s.wait_for("the reply", |s| {
            has(s, "working") && s.status().contains("generating")
        });
        (s, log)
    }

    #[cfg(windows)]
    fn closed_after(exit: &str) -> (Duration, String) {
        let (mut s, log) = replying(exit);
        let asked = std::time::Instant::now();
        s.close_window();
        s.wait_end();
        let waited = asked.elapsed();
        (waited, std::fs::read_to_string(log).expect("console log"))
    }

    #[cfg(windows)]
    #[test]
    fn a_closed_console_waits_until_the_reply_is_saved() {
        let (waited, log) = closed_after("exit-takes 1500");
        assert!(waited >= Duration::from_millis(1_400), "{waited:?}\n{log}");
        assert!(!log.contains(AT_RISK), "{log}");
        assert!(
            !log.contains("left before the session was settled"),
            "{log}"
        );
    }

    #[cfg(windows)]
    #[test]
    fn a_closed_console_is_given_up_on_after_three_seconds() {
        let (waited, log) = closed_after("exit-hangs");
        assert!(waited >= Duration::from_millis(2_900), "{waited:?}\n{log}");
        assert!(waited < Duration::from_secs(5), "{waited:?}\n{log}");
        assert_eq!(log.matches(AT_RISK).count(), 1, "{log}");
    }

    #[cfg(unix)]
    fn is_waited_for(number: libc::c_int) {
        let (mut s, log) = replying("exit-takes 7000");
        let asked = std::time::Instant::now();
        s.signal(number);
        while s.is_running() && asked.elapsed() < Duration::from_secs(12) {
            s.settle(Duration::from_millis(100));
        }
        let waited = asked.elapsed();
        let over = !s.is_running();
        assert!(over, "{}", s.dump());
        assert!(waited >= Duration::from_secs(6), "left after {waited:?}");
        let log = std::fs::read_to_string(log).expect("console log");
        assert!(
            !log.contains("left before the session was settled"),
            "{log}"
        );
        assert!(!has(&s, "may not have been saved"), "{}", s.dump());
    }

    #[cfg(unix)]
    #[test]
    fn a_terminated_window_waits_until_the_reply_is_saved() {
        is_waited_for(libc::SIGTERM);
    }

    #[cfg(unix)]
    #[test]
    fn a_closed_window_waits_until_the_reply_is_saved() {
        is_waited_for(libc::SIGHUP);
    }

    #[cfg(unix)]
    fn still_waits(s: &mut Session) {
        s.settle(Duration::from_millis(500));
        assert!(s.is_running(), "{}", s.dump());
    }

    #[cfg(unix)]
    fn ends_at_once(mut s: Session) {
        let asked = std::time::Instant::now();
        s.signal(libc::SIGTERM);
        let (_, died_of) = s.wait_end();
        assert!(asked.elapsed() < Duration::from_secs(1), "{}", s.dump());
        let died_of = died_of.unwrap_or_default();
        assert!(died_of.contains("Terminated"), "{died_of:?}");
    }

    #[cfg(unix)]
    #[test]
    fn a_second_hangup_changes_nothing_and_a_termination_ends_at_once() {
        for first in [libc::SIGHUP, libc::SIGTERM] {
            let (mut s, _) = replying("exit-hangs");
            s.signal(first);
            s.signal(libc::SIGHUP);
            still_waits(&mut s);
            s.signal(libc::SIGHUP);
            still_waits(&mut s);
            ends_at_once(s);
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_termination_right_after_a_hangup_belongs_to_the_same_closing() {
        let (mut s, _) = replying("exit-hangs");
        s.signal(libc::SIGHUP);
        s.signal(libc::SIGTERM);
        still_waits(&mut s);
        ends_at_once(s);
    }

    #[cfg(unix)]
    #[test]
    fn a_termination_some_time_after_a_hangup_ends_at_once() {
        let (mut s, _) = replying("exit-hangs");
        s.signal(libc::SIGHUP);
        s.settle(Duration::from_millis(300));
        assert!(s.is_running(), "{}", s.dump());
        ends_at_once(s);
    }

    #[cfg(unix)]
    #[test]
    fn a_second_termination_ends_at_once() {
        let (mut s, _) = replying("exit-hangs");
        s.signal(libc::SIGTERM);
        s.wait_for("what the exit waits for", |s| has(s, "Saving before exit…"));
        ends_at_once(s);
    }

    #[cfg(unix)]
    #[test]
    fn a_reply_given_up_on_is_said_to_be_at_risk_on_the_terminal_and_in_the_log() {
        let (mut s, log) = replying("exit-hangs");
        s.signal(libc::SIGTERM);
        s.wait_for("what the exit waits for", |s| has(s, "Saving before exit…"));
        s.send(CTRL_C);
        s.wait_end();
        assert!(has(&s, AT_RISK), "{}", s.dump());
        let log = std::fs::read_to_string(log).expect("console log");
        assert_eq!(log.matches(AT_RISK).count(), 1, "{log}");
    }
}

#[cfg(unix)]
mod focus {
    use super::*;

    const ON: &[u8] = b"\x1b[?1004h";
    const OFF: &[u8] = b"\x1b[?1004l";
    const CALM: &str = "await-input\nassistant hello\nend\n";

    fn start(script: &str, program: &str) -> Session {
        let (mut spec, dir) = Spawn::demo(script, 90, 24);
        spec.env.push(("TERM_PROGRAM".into(), program.into()));
        let mut s = Session::start(spec, dir);
        s.wait_for("first frame", |s| s.first_frame_at.is_some());
        s
    }

    #[track_caller]
    fn switched(s: &Session, at_least: usize) {
        assert_eq!(s.count(ON), s.count(OFF), "{}", s.dump());
        assert!(s.count(ON) >= at_least, "{}", s.dump());
        let last = |needle: &[u8]| s.raw.windows(needle.len()).rposition(|w| w == needle);
        assert!(last(OFF) > last(ON), "left on");
    }

    fn type_and_quit(s: &mut Session) {
        s.send(b"\x1b[O");
        s.send(b"\x1b[I");
        s.send(b"still typing");
        s.wait_for("the draft without the reports", |s| {
            s.draft_lines().concat() == "still typing"
        });
        s.send(CTRL_C);
        s.send(CTRL_C);
        assert_eq!(s.wait_exit(), 0);
    }

    #[test]
    fn a_normal_exit_switches_the_reports_off() {
        let mut s = start(CALM, "vscode");
        assert_eq!((s.count(ON), s.count(OFF)), (1, 0));
        type_and_quit(&mut s);
        switched(&s, 1);
    }

    #[test]
    fn a_crash_switches_the_reports_off() {
        let mut s = start("user before\npanic\n", "vscode");
        s.send(F12);
        s.send(F12);
        assert_ne!(s.wait_exit(), 0);
        switched(&s, 1);
    }

    #[test]
    fn a_fatal_signal_and_a_termination_switch_the_reports_off() {
        for number in [libc::SIGABRT, libc::SIGTERM, libc::SIGHUP] {
            let mut s = start(CALM, "vscode");
            s.signal(number);
            s.wait_end();
            switched(&s, 1);
        }
    }

    #[test]
    fn a_suspend_switches_the_reports_off_and_the_resume_on_again() {
        for outside in [false, true] {
            let mut s = start(CALM, "vscode");
            if outside {
                s.signal(libc::SIGTSTP);
            } else {
                s.send(b"\x1a");
            }
            s.wait_for("the reports off while stopped", |s| s.count(OFF) == 1);
            s.settle(Duration::from_millis(200));
            s.signal(libc::SIGCONT);
            s.wait_for("the reports on again", |s| s.count(ON) == 2);
            type_and_quit(&mut s);
            switched(&s, 2);
        }
    }

    #[test]
    fn a_panicking_kernel_callback_leaves_the_reports_off() {
        let mut s = start("callback-panic\nawait-input\n", "vscode");
        s.send(F12);
        s.wait_for("the reports off", |s| s.count(OFF) == 1);
        s.settle(Duration::from_millis(200));
        for _ in 0..3 {
            s.try_send(CTRL_C);
            s.settle(Duration::from_millis(100));
        }
        s.wait_end();
        switched(&s, 1);
    }

    #[test]
    fn a_terminal_not_known_to_support_them_is_never_asked() {
        for program in ["Apple_Terminal", "SomethingNew"] {
            let mut s = start(CALM, program);
            type_and_quit(&mut s);
            assert_eq!((s.count(ON), s.count(OFF)), (0, 0), "{program}");
        }
    }
}
