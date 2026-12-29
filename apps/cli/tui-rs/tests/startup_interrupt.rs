mod common;

#[cfg(unix)]
use std::time::Duration;
#[cfg(unix)]
use std::time::Instant;

use common::Answers;
#[cfg(unix)]
use common::CTRL_C;
use common::PLAY_SPLASH;
use common::Session;
use common::Spawn;

#[cfg(unix)]
const LEAVE: &[u8] = b"\x1b[?1049l";

#[cfg(unix)]
fn signal_name(signal: libc::c_int) -> String {
    let name = unsafe { libc::strsignal(signal) };
    assert!(!name.is_null(), "no name for signal {signal}");
    unsafe { std::ffi::CStr::from_ptr(name) }
        .to_string_lossy()
        .into_owned()
}

fn starting_with_splash(script: &str) -> Session {
    let (mut spec, dir) = Spawn::demo(script, 100, 30);
    spec.env.push((PLAY_SPLASH.to_string(), "1".to_string()));
    spec.answers = Answers {
        kitty: false,
        da1: true,
    };
    let mut s = Session::start(spec, dir);
    s.wait_for("a splash frame", |s| {
        s.lines()
            .iter()
            .take(10)
            .any(|l| l.chars().any(|c| "MetaskLb".contains(c)))
    });
    s
}

#[cfg(unix)]
#[test]
fn ctrl_c_while_the_kernel_is_still_starting_restores_the_terminal_and_ends_like_sigint() {
    let mut s = starting_with_splash("startup 30000\npace manual\n");
    assert_eq!(s.count(LEAVE), 0, "{}", s.dump());
    let sent = Instant::now();
    s.send(CTRL_C);
    let (_, signal) = s.wait_end();
    assert!(
        sent.elapsed() < Duration::from_secs(3),
        "{:?}",
        sent.elapsed()
    );
    assert_eq!(signal, Some(signal_name(libc::SIGINT)), "{}", s.dump());
    assert_eq!(s.count(LEAVE), 1, "{}", s.dump());
    assert_eq!(s.count(b"\x1b[?2004l"), 1, "{}", s.dump());
    assert!(s.count(b"\x1b[?25h") >= 1, "{}", s.dump());
}

#[cfg(unix)]
#[test]
fn external_user_signal_restores_the_terminal_during_startup() {
    let mut s = starting_with_splash("startup 5000\npace manual\n");
    assert_eq!(s.count(LEAVE), 0, "{}", s.dump());
    let sent = Instant::now();
    s.signal(libc::SIGUSR1);
    s.wait_for("terminal restored during startup", |s| {
        let lflag = s.termios_lflag().expect("termios");
        s.count(LEAVE) == 1 && lflag & libc::ICANON != 0 && lflag & libc::ECHO != 0
    });
    assert!(sent.elapsed() < Duration::from_secs(3), "{}", s.dump());
    let (_, signal) = s.wait_end();
    assert_eq!(signal, Some(signal_name(libc::SIGUSR1)), "{}", s.dump());
    assert_eq!(s.count(LEAVE), 1, "{}", s.dump());
    assert_eq!(s.count(b"\x1b[?2004l"), 1, "{}", s.dump());
}

#[test]
fn keys_typed_while_the_kernel_starts_reach_the_input_box_in_order() {
    let mut s = starting_with_splash("startup 3000\npace manual\n");
    s.send(b"hi there");
    s.wait_for("typed text", |s| {
        s.draft_lines() == vec!["hi there".to_string()]
    });
}
