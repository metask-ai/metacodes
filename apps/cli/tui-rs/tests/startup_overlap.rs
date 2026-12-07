use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::time::Duration;
use std::time::Instant;

use crossterm::event::Event;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;

use metacodes_tui::app::run::Startup;
use metacodes_tui::app::run::Waited;
use metacodes_tui::app::run::alongside;
use metacodes_tui::app::run::wait_for_start;
use metacodes_tui::app::splash_play::Clock;
use metacodes_tui::app::splash_play::RealClock;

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
            let mut clock = RealClock::with_input(stop.clone(), no_key);
            let asked = Instant::now();
            stop.load(Ordering::SeqCst)
                && clock.wait_key(PATIENCE)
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
    assert_eq!(wait_for_start(&done, &mut next), Waited::Interrupted);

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
        wait_for_start(&done, &mut next),
        Waited::Ready(vec![
            key(KeyCode::Char('h'), KeyModifiers::NONE),
            key(KeyCode::Char('i'), KeyModifiers::NONE),
        ])
    );
    assert_eq!(asked, 3);

    let mut next =
        |_: Duration| -> Option<Event> { panic!("nothing is read once the kernel is up") };
    assert_eq!(wait_for_start(&done, &mut next), Waited::Ready(Vec::new()));
}
