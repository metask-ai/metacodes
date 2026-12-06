use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::time::Duration;
use std::time::Instant;

use metacodes_tui::app::run::alongside;
use metacodes_tui::app::splash_play::Clock;
use metacodes_tui::app::splash_play::RealClock;

const PATIENCE: Duration = Duration::from_secs(5);

#[test]
fn the_kernel_starts_while_the_splash_is_still_playing() {
    let (splash_began, splash_seen) = mpsc::channel();
    let (start_began, start_seen) = mpsc::channel();
    let (shown, started) = alongside(
        move |_stop| {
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
        |stop: Arc<AtomicBool>| {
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
        |_stop| "wordmark",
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
        |stop: Arc<AtomicBool>| {
            let deadline = Instant::now() + PATIENCE;
            while !stop.load(Ordering::SeqCst) && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(5));
            }
            let mut clock = RealClock::stoppable(stop.clone());
            stop.load(Ordering::SeqCst) && clock.wait_key(PATIENCE)
        },
        || Err::<(), _>("unknown provider".to_string()),
    );
    assert!(shown, "the splash never heard the start failed");
    assert_eq!(started, Err("unknown provider".to_string()));
    assert!(began.elapsed() < Duration::from_secs(2));
}
