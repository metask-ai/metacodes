use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::thread;
use std::time::Duration;
use std::time::Instant;

static PAUSED: AtomicBool = AtomicBool::new(false);
static IDLE: AtomicBool = AtomicBool::new(false);

const POLL: Duration = Duration::from_millis(50);
const PAUSE_WAIT: Duration = Duration::from_millis(500);

pub enum Read {
    Event(crossterm::event::Event),
    Closed,
}

pub fn spawn<F>(mut deliver: F)
where
    F: FnMut(Read) -> bool + Send + 'static,
{
    thread::spawn(move || {
        loop {
            if PAUSED.load(Ordering::SeqCst) {
                IDLE.store(true, Ordering::SeqCst);
                thread::sleep(Duration::from_millis(5));
                continue;
            }
            match crossterm::event::poll(POLL) {
                Ok(false) => {}
                Ok(true) => match crossterm::event::read() {
                    Ok(ev) => {
                        if !deliver(Read::Event(ev)) {
                            return;
                        }
                    }
                    Err(_) => {
                        deliver(Read::Closed);
                        return;
                    }
                },
                Err(_) => {
                    deliver(Read::Closed);
                    return;
                }
            }
        }
    });
}

pub fn pause() -> bool {
    IDLE.store(false, Ordering::SeqCst);
    PAUSED.store(true, Ordering::SeqCst);
    let deadline = Instant::now() + PAUSE_WAIT;
    while !IDLE.load(Ordering::SeqCst) {
        if Instant::now() > deadline {
            return false;
        }
        thread::sleep(Duration::from_millis(2));
    }
    true
}

pub fn resume() {
    PAUSED.store(false, Ordering::SeqCst);
}
