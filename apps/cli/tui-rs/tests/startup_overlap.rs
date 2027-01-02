use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::time::Duration;
use std::time::Instant;

use crossterm::event::Event;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyEventState;
use crossterm::event::KeyModifiers;
use crossterm::event::MouseEvent;
use crossterm::event::MouseEventKind;

use metacodes_tui::app::run::Startup;
use metacodes_tui::app::run::Waited;
use metacodes_tui::app::run::alongside;
use metacodes_tui::app::run::wait_for_start;
use metacodes_tui::app::splash_play::Clock;
use metacodes_tui::app::splash_play::Input;
use metacodes_tui::app::splash_play::KeyPresses;
use metacodes_tui::app::splash_play::Outcome;
use metacodes_tui::app::splash_play::Played;
use metacodes_tui::app::splash_play::Readable;
use metacodes_tui::app::splash_play::RealClock;
use metacodes_tui::app::splash_play::Woken;
use metacodes_tui::app::splash_play::outcome_line;
use metacodes_tui::view::splash::Background;
use metacodes_tui::view::splash::ColorMode;
use metacodes_tui::view::splash::SplashStyle;
use metacodes_tui::view::splash::layout_for;
use ratatui::Terminal;
use ratatui::TerminalOptions;
use ratatui::Viewport;
use ratatui::backend::CrosstermBackend;
use ratatui::layout::Rect;

const PATIENCE: Duration = Duration::from_secs(5);

#[test]
fn the_kernel_starts_while_the_splash_is_still_playing() {
    let (splash_began, splash_seen) = mpsc::channel();
    let (start_began, start_seen) = mpsc::channel();
    let (shown, started) = alongside(
        move |_: Startup| {
            splash_began.send(()).unwrap();
            start_seen.recv_timeout(PATIENCE).is_ok()
        },
        move || {
            start_began.send(()).unwrap();
            splash_seen
                .recv_timeout(PATIENCE)
                .map_err(|_| "the splash never began")
        },
    );
    assert!(
        shown,
        "the kernel start had not begun while the splash played"
    );
    assert_eq!(started, Ok(()));
}

#[test]
fn a_kernel_ready_first_lets_the_splash_play_to_its_end() {
    let began = Instant::now();
    let (shown, started) = alongside(
        |startup: Startup| {
            let stop = startup.stop;
            std::thread::sleep(Duration::from_millis(300));
            !stop.load(Ordering::SeqCst)
        },
        || Ok::<_, String>(7),
    );
    assert!(shown, "the splash was told to stop");
    assert_eq!(started, Ok(7));
    assert!(began.elapsed() >= Duration::from_millis(300));
}

#[test]
fn a_splash_done_first_waits_for_the_kernel() {
    let began = Instant::now();
    let (shown, started) = alongside(
        |_: Startup| "wordmark",
        || {
            std::thread::sleep(Duration::from_millis(300));
            Ok::<_, String>(9)
        },
    );
    assert_eq!(shown, "wordmark");
    assert_eq!(started, Ok(9));
    assert!(began.elapsed() >= Duration::from_millis(300));
}

#[test]
fn a_failed_start_stops_the_splash_at_once() {
    let began = Instant::now();
    let (shown, started) = alongside(
        |startup: Startup| {
            let stop = startup.stop;
            let deadline = Instant::now() + PATIENCE;
            while !stop.load(Ordering::SeqCst) && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(5));
            }
            let mut clock = RealClock::with_input(stop.clone(), Readable(no_key));
            let asked = Instant::now();
            stop.load(Ordering::SeqCst)
                && clock.wait_key(PATIENCE) == Woken::Stop
                && asked.elapsed() < Duration::from_millis(200)
        },
        || Err::<(), _>("unknown provider".to_string()),
    );
    assert!(shown, "the splash never heard the start failed");
    assert_eq!(started, Err("unknown provider".to_string()));
    assert!(began.elapsed() < Duration::from_secs(2));
}

fn no_key(wait: Duration) -> bool {
    std::thread::sleep(wait.min(Duration::from_secs(1)));
    false
}

#[cfg(unix)]
fn assert_startup_external_signal_ends_wait(sig: libc::c_int) {
    let status = unsafe {
        match libc::fork() {
            -1 => panic!("fork"),
            0 => {
                libc::signal(sig, libc::SIG_DFL);
                metacodes_tui::term::rescue::arm_mode_only();
                let done = AtomicBool::new(false);
                let mut next = |_: Duration| {
                    libc::raise(sig);
                    done.store(true, Ordering::SeqCst);
                    None
                };
                let waited = wait_for_start(&done, Vec::new(), &mut next);
                libc::alarm(0);
                let code = if metacodes_tui::term::ended_by() != Some(sig) {
                    2
                } else if matches!(waited, Waited::Ready(_)) {
                    1
                } else {
                    0
                };
                libc::_exit(code);
            }
            pid => {
                let mut status = 0;
                while libc::waitpid(pid, &mut status, 0) < 0 {}
                status
            }
        }
    };
    assert!(libc::WIFEXITED(status), "signal {sig}: {status}");
    assert_eq!(libc::WEXITSTATUS(status), 0, "signal {sig}");
}

#[cfg(unix)]
#[test]
fn startup_external_sigint_ends_wait() {
    assert_startup_external_signal_ends_wait(libc::SIGINT);
}

#[cfg(unix)]
#[test]
fn startup_external_sigusr1_ends_wait() {
    assert_startup_external_signal_ends_wait(libc::SIGUSR1);
}

#[cfg(unix)]
#[test]
fn startup_external_sigusr2_ends_wait() {
    assert_startup_external_signal_ends_wait(libc::SIGUSR2);
}

#[cfg(unix)]
#[test]
fn startup_external_signal_stops_the_splash_clock() {
    let status = unsafe {
        match libc::fork() {
            -1 => panic!("fork"),
            0 => {
                libc::signal(libc::SIGUSR1, libc::SIG_DFL);
                metacodes_tui::term::rescue::arm_mode_only();
                let mut clock = RealClock::with_input(
                    std::sync::Arc::new(AtomicBool::new(false)),
                    Readable(|_| false),
                );
                libc::raise(libc::SIGUSR1);
                let stopped = clock.wait_key(Duration::from_millis(1)) == Woken::Stop;
                libc::alarm(0);
                libc::_exit(if stopped { 0 } else { 1 });
            }
            pid => {
                let mut status = 0;
                while libc::waitpid(pid, &mut status, 0) < 0 {}
                status
            }
        }
    };
    assert!(libc::WIFEXITED(status), "{status}");
    assert_eq!(libc::WEXITSTATUS(status), 0);
}

fn key(code: KeyCode, modifiers: KeyModifiers) -> Event {
    Event::Key(KeyEvent::new(code, modifiers))
}

#[test]
fn ctrl_c_while_the_kernel_starts_interrupts_and_other_keys_wait_their_turn() {
    let done = AtomicBool::new(false);
    let mut typed = vec![
        key(KeyCode::Char('c'), KeyModifiers::CONTROL),
        key(KeyCode::Char('h'), KeyModifiers::NONE),
    ];
    let mut next = |_: Duration| typed.pop();
    assert_eq!(
        wait_for_start(&done, Vec::new(), &mut next),
        Waited::Interrupted
    );

    let mut typed = vec![
        key(KeyCode::Char('i'), KeyModifiers::NONE),
        key(KeyCode::Char('h'), KeyModifiers::NONE),
    ];
    let mut asked = 0;
    let mut next = |_: Duration| {
        asked += 1;
        if typed.is_empty() {
            done.store(true, Ordering::SeqCst);
        }
        typed.pop()
    };
    assert_eq!(
        wait_for_start(&done, Vec::new(), &mut next),
        Waited::Ready(vec![
            key(KeyCode::Char('h'), KeyModifiers::NONE),
            key(KeyCode::Char('i'), KeyModifiers::NONE),
        ])
    );
    assert_eq!(asked, 3);

    let mut next =
        |_: Duration| -> Option<Event> { panic!("nothing is read once the kernel is up") };
    assert_eq!(
        wait_for_start(&done, Vec::new(), &mut next),
        Waited::Ready(Vec::new())
    );
}

fn released(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new_with_kind_and_state(
        code,
        KeyModifiers::NONE,
        KeyEventKind::Release,
        KeyEventState::NONE,
    ))
}

fn moved() -> Event {
    Event::Mouse(MouseEvent {
        kind: MouseEventKind::Moved,
        column: 3,
        row: 4,
        modifiers: KeyModifiers::NONE,
    })
}

fn console(events: Vec<Event>) -> impl FnMut(Duration) -> Option<Event> {
    let mut events = events.into_iter();
    move |_| events.next()
}

#[test]
fn console_events_that_are_not_typed_keep_the_splash_playing() {
    let mut input = KeyPresses::new(console(vec![
        released(KeyCode::Enter),
        Event::FocusGained,
        moved(),
        Event::FocusLost,
        Event::Resize(80, 24),
    ]));
    assert!(!input.key_within(Duration::from_millis(30)));
    assert_eq!(input.take_typed(), Vec::new());

    let stop = std::sync::Arc::new(AtomicBool::new(false));
    let mut clock = RealClock::with_input(
        stop,
        KeyPresses::new(console(vec![
            released(KeyCode::Enter),
            Event::FocusGained,
            moved(),
        ])),
    );
    assert_eq!(clock.wait_key(Duration::from_millis(30)), Woken::Due);
    assert_eq!(clock.take_typed(), Vec::new());
}

#[test]
fn a_key_pressed_on_the_console_skips_the_splash_and_reaches_the_composer() {
    let mut input = KeyPresses::new(console(vec![
        released(KeyCode::Enter),
        Event::FocusGained,
        moved(),
        key(KeyCode::Char('h'), KeyModifiers::NONE),
        key(KeyCode::Char('i'), KeyModifiers::NONE),
    ]));
    assert!(input.key_within(PATIENCE));
    assert_eq!(
        input.take_typed(),
        vec![key(KeyCode::Char('h'), KeyModifiers::NONE)]
    );
    assert_eq!(input.take_typed(), Vec::new());

    let mut pasted = KeyPresses::new(console(vec![Event::Paste("ls".to_string())]));
    assert!(pasted.key_within(PATIENCE));
    assert_eq!(pasted.take_typed(), vec![Event::Paste("ls".to_string())]);
}

#[test]
fn keys_typed_during_the_splash_come_before_later_ones_and_ctrl_c_still_interrupts() {
    let done = AtomicBool::new(false);
    let mut later = vec![key(KeyCode::Char('i'), KeyModifiers::NONE)];
    let mut next = |_: Duration| {
        let event = later.pop();
        if event.is_none() {
            done.store(true, Ordering::SeqCst);
        }
        event
    };
    assert_eq!(
        wait_for_start(
            &done,
            vec![key(KeyCode::Char('h'), KeyModifiers::NONE)],
            &mut next
        ),
        Waited::Ready(vec![
            key(KeyCode::Char('h'), KeyModifiers::NONE),
            key(KeyCode::Char('i'), KeyModifiers::NONE),
        ])
    );

    let mut next =
        |_: Duration| -> Option<Event> { panic!("nothing is read once the kernel is up") };
    assert_eq!(
        wait_for_start(
            &done,
            vec![key(KeyCode::Char('h'), KeyModifiers::NONE)],
            &mut next
        ),
        Waited::Ready(vec![key(KeyCode::Char('h'), KeyModifiers::NONE)])
    );

    let starting = AtomicBool::new(false);
    let mut next = |_: Duration| -> Option<Event> { panic!("the typed ctrl+c is read first") };
    assert_eq!(
        wait_for_start(
            &starting,
            vec![key(KeyCode::Char('c'), KeyModifiers::CONTROL)],
            &mut next
        ),
        Waited::Interrupted
    );
}

fn typed(c: char) -> Event {
    key(KeyCode::Char(c), KeyModifiers::NONE)
}

fn arriving(steps: Vec<Option<Event>>) -> impl FnMut(Duration) -> Option<Event> {
    let mut steps = steps.into_iter();
    move |wait| match steps.next() {
        Some(step) => step,
        None => {
            std::thread::sleep(wait.min(Duration::from_millis(50)));
            None
        }
    }
}

#[test]
fn keys_already_queued_at_launch_keep_the_splash_playing_and_reach_the_composer_first() {
    let stop = std::sync::Arc::new(AtomicBool::new(false));
    let mut clock = RealClock::with_input(
        stop,
        KeyPresses::new(arriving(vec![
            Some(typed('h')),
            Some(released(KeyCode::Enter)),
            Some(Event::FocusGained),
            Some(typed('i')),
        ])),
    );
    assert_eq!(clock.queued(), &[typed('h'), typed('i')]);
    assert_eq!(clock.wait_key(Duration::from_millis(30)), Woken::Due);

    let done = AtomicBool::new(false);
    let mut later = vec![typed('x')];
    let mut next = |_: Duration| {
        let event = later.pop();
        if event.is_none() {
            done.store(true, Ordering::SeqCst);
        }
        event
    };
    assert_eq!(
        wait_for_start(&done, clock.take_typed(), &mut next),
        Waited::Ready(vec![typed('h'), typed('i'), typed('x')])
    );
}

#[test]
fn a_key_typed_during_the_splash_still_skips_it_after_the_queued_ones() {
    let stop = std::sync::Arc::new(AtomicBool::new(false));
    let mut clock = RealClock::with_input(
        stop,
        KeyPresses::new(arriving(vec![Some(typed('h')), None, Some(typed('x'))])),
    );
    assert_eq!(clock.wait_key(PATIENCE), Woken::Key);
    assert_eq!(clock.take_typed(), vec![typed('h'), typed('x')]);
    assert_eq!(clock.take_typed(), Vec::new());
}

struct Sized100x30<'a, I>(&'a mut RealClock<I>);

impl<I: Input> Clock for Sized100x30<'_, I> {
    fn now(&mut self) -> Duration {
        self.0.now()
    }

    fn wait_key(&mut self, until: Duration) -> Woken {
        self.0.wait_key(until)
    }

    fn size(&mut self) -> Option<(u16, u16)> {
        Some((100, 30))
    }
}

#[test]
fn typeahead_queued_at_launch_lets_the_whole_splash_play() {
    let stop = std::sync::Arc::new(AtomicBool::new(false));
    let mut clock = RealClock::with_input(
        stop,
        KeyPresses::new(arriving(vec![Some(typed('\n')), Some(typed('l'))])),
    );
    let mut terminal = Terminal::with_options(
        CrosstermBackend::new(std::io::sink()),
        TerminalOptions {
            viewport: Viewport::Fixed(Rect::new(0, 0, 100, 30)),
        },
    )
    .expect("terminal");
    let style = SplashStyle {
        mode: ColorMode::None,
        bg: Background::Dark,
    };
    let played = metacodes_tui::app::splash_play::play(
        &mut terminal,
        layout_for(100, 30).expect("layout"),
        style,
        3,
        &mut Sized100x30(&mut clock),
    )
    .expect("played");
    assert_eq!(played.outcome, Outcome::Completed);
    assert!(played.frames > 10, "{} frames", played.frames);
    assert!(played.wordmark.is_some());
    assert_eq!(clock.take_typed(), vec![typed('\n'), typed('l')]);
}

#[test]
fn the_console_log_names_how_the_splash_ended_and_the_key_that_ended_it() {
    let played = |outcome| Played {
        outcome,
        frames: 3,
        wordmark: None,
    };
    assert_eq!(
        outcome_line(
            &played(Outcome::SkippedByKey),
            Duration::from_millis(99),
            2,
            &[typed('h'), typed('i'), typed('x')]
        ),
        "splash outcome=skipped_by_key frames=3 elapsed_ms=99 queued=2 key=Char('x') modifiers=KeyModifiers(0x0)"
    );
    assert_eq!(
        outcome_line(
            &played(Outcome::SkippedByKey),
            Duration::from_millis(40),
            0,
            &[Event::Paste("secret".to_string())]
        ),
        "splash outcome=skipped_by_key frames=3 elapsed_ms=40 queued=0 key=paste"
    );
    assert_eq!(
        outcome_line(
            &played(Outcome::Completed),
            Duration::from_millis(1500),
            1,
            &[typed('h')]
        ),
        "splash outcome=completed frames=3 elapsed_ms=1500 queued=1"
    );
    assert_eq!(
        outcome_line(&played(Outcome::Stopped), Duration::from_millis(5), 0, &[]),
        "splash outcome=stopped frames=3 elapsed_ms=5 queued=0"
    );
}
