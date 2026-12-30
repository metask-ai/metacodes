use std::sync::atomic::AtomicBool;

use crossterm::event::Event;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;
use crossterm::event::MouseEventKind;
use std::sync::atomic::Ordering;
use std::thread;
use std::time::Duration;
use std::time::Instant;

static PAUSED: AtomicBool = AtomicBool::new(false);
static IDLE: AtomicBool = AtomicBool::new(false);

const POLL: Duration = Duration::from_millis(50);
const PAUSE_WAIT: Duration = Duration::from_millis(500);
pub const LONE_ESC_WAIT: Duration = Duration::from_millis(100);
pub const LONE_ESC_WAIT_SSH: Duration = Duration::from_millis(500);

pub fn lone_esc_wait(ssh: bool) -> Duration {
    if ssh {
        LONE_ESC_WAIT_SSH
    } else {
        LONE_ESC_WAIT
    }
}

pub enum Read {
    Event(crossterm::event::Event),
    Closed,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
enum Stage {
    #[default]
    Ground,
    OscLead,
    OscCode,
    DcsLead,
    Body,
}

#[derive(Debug, Default)]
pub struct AnswerFilter {
    stage: Stage,
    held: Vec<Event>,
}

pub const BS: u8 = 0x08;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Erase {
    Known(u8),
    Unknown,
    NoTermios,
}

impl Erase {
    pub fn from_tty(saved: Option<u8>, controlling: impl FnOnce() -> Option<u8>) -> Self {
        match saved.or_else(controlling) {
            Some(erase) => Erase::Known(erase),
            None => Erase::Unknown,
        }
    }

    fn bs_is_backspace(self) -> bool {
        matches!(self, Erase::Known(BS) | Erase::Unknown)
    }
}

pub fn erase_key(key: KeyEvent, erase: Erase) -> KeyEvent {
    if key.code != KeyCode::Backspace
        || !erase.bs_is_backspace()
        || !key.modifiers.contains(KeyModifiers::CONTROL)
    {
        return key;
    }
    KeyEvent {
        modifiers: key.modifiers - KeyModifiers::CONTROL,
        ..key
    }
}

fn key_of(ev: &Event) -> Option<(KeyCode, KeyModifiers)> {
    match ev {
        Event::Key(k) if k.kind == KeyEventKind::Press => Some((k.code, k.modifiers)),
        _ => None,
    }
}

impl AnswerFilter {
    pub fn feed(&mut self, ev: Event) -> Vec<Event> {
        let key = key_of(&ev);
        match self.stage {
            Stage::Ground => match key {
                Some((KeyCode::Char(']'), m))
                    if m.contains(KeyModifiers::ALT) && !m.contains(KeyModifiers::CONTROL) =>
                {
                    self.stage = Stage::OscLead;
                    self.held.push(ev);
                    Vec::new()
                }
                Some((KeyCode::Char('P'), m))
                    if m.contains(KeyModifiers::ALT) && !m.contains(KeyModifiers::CONTROL) =>
                {
                    self.stage = Stage::DcsLead;
                    self.held.push(ev);
                    Vec::new()
                }
                _ => vec![ev],
            },
            Stage::OscLead | Stage::OscCode => match key {
                Some((KeyCode::Char(c), KeyModifiers::NONE)) if c.is_ascii_digit() => {
                    self.stage = Stage::OscCode;
                    self.held.push(ev);
                    Vec::new()
                }
                Some((KeyCode::Char(';'), KeyModifiers::NONE)) if self.stage == Stage::OscCode => {
                    self.stage = Stage::Body;
                    self.held.clear();
                    Vec::new()
                }
                _ => self.give_back(ev),
            },
            Stage::DcsLead => match key {
                Some((KeyCode::Char(c), m))
                    if (c == '>' || c.is_ascii_digit())
                        && !m.intersects(KeyModifiers::ALT | KeyModifiers::CONTROL) =>
                {
                    self.stage = Stage::Body;
                    self.held.clear();
                    Vec::new()
                }
                _ => self.give_back(ev),
            },
            Stage::Body => match key {
                Some((KeyCode::Char('g'), KeyModifiers::CONTROL)) => {
                    self.stage = Stage::Ground;
                    Vec::new()
                }
                Some((KeyCode::Char('\\'), m)) if m.contains(KeyModifiers::ALT) => {
                    self.stage = Stage::Ground;
                    Vec::new()
                }
                Some((KeyCode::Char(_), m)) if (m - KeyModifiers::SHIFT).is_empty() => Vec::new(),
                _ => {
                    self.stage = Stage::Ground;
                    vec![ev]
                }
            },
        }
    }

    pub fn flush(&mut self) -> Vec<Event> {
        let stage = std::mem::take(&mut self.stage);
        let held = std::mem::take(&mut self.held);
        match stage {
            Stage::Body | Stage::Ground => Vec::new(),
            _ => held,
        }
    }

    fn give_back(&mut self, ev: Event) -> Vec<Event> {
        let mut out = self.flush();
        out.extend(self.feed(ev));
        out
    }
}

pub fn pointer_moved(ev: &Event) -> bool {
    matches!(ev, Event::Mouse(mouse) if mouse.kind == MouseEventKind::Moved)
}

pub fn taken(filter: &mut AnswerFilter, ev: Event) -> Vec<Event> {
    if pointer_moved(&ev) {
        return Vec::new();
    }
    filter.feed(ev)
}

pub fn spawn<F>(held: Vec<Event>, mut deliver: F)
where
    F: FnMut(Read) -> bool + Send + 'static,
{
    thread::spawn(move || {
        crossterm::event::set_lone_esc_wait(lone_esc_wait(
            super::env::TerminalEnv::from_process().ssh,
        ));
        let mut filter = AnswerFilter::default();
        for ev in held {
            for ev in taken(&mut filter, ev) {
                if !deliver(Read::Event(ev)) {
                    return;
                }
            }
        }
        loop {
            if PAUSED.load(Ordering::SeqCst) {
                if !IDLE.load(Ordering::SeqCst)
                    && crossterm::event::release_held_escape()
                    && let Ok(true) = crossterm::event::poll(Duration::ZERO)
                    && let Ok(ev) = crossterm::event::read()
                {
                    for ev in taken(&mut filter, ev) {
                        if !deliver(Read::Event(ev)) {
                            return;
                        }
                    }
                }
                IDLE.store(true, Ordering::SeqCst);
                thread::sleep(Duration::from_millis(5));
                continue;
            }
            match crossterm::event::poll(POLL) {
                Ok(false) => {
                    for ev in filter.flush() {
                        if !deliver(Read::Event(ev)) {
                            return;
                        }
                    }
                }
                Ok(true) => match crossterm::event::read() {
                    Ok(ev) => {
                        for ev in taken(&mut filter, ev) {
                            if !deliver(Read::Event(ev)) {
                                return;
                            }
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

#[cfg(test)]
mod tests {
    use super::*;
    use crossterm::event::KeyEvent;

    fn key(code: KeyCode, mods: KeyModifiers) -> Event {
        Event::Key(KeyEvent::new(code, mods))
    }

    #[test]
    fn altgr_bracket_is_not_an_osc_lead() {
        let mut filter = AnswerFilter::default();
        let out = filter.feed(key(
            KeyCode::Char(']'),
            KeyModifiers::CONTROL | KeyModifiers::ALT,
        ));
        assert_eq!(out.len(), 1);
        assert_eq!(filter.flush().len(), 0);
    }

    #[test]
    fn altgr_capital_p_is_not_a_dcs_lead() {
        let mut filter = AnswerFilter::default();
        let out = filter.feed(key(
            KeyCode::Char('P'),
            KeyModifiers::CONTROL | KeyModifiers::ALT,
        ));
        assert_eq!(out.len(), 1);
    }

    #[test]
    fn plain_alt_bracket_still_starts_an_osc_reply() {
        let mut filter = AnswerFilter::default();
        let out = filter.feed(key(KeyCode::Char(']'), KeyModifiers::ALT));
        assert!(out.is_empty());
    }

    #[test]
    fn lone_esc_wait_extends_only_for_ssh() {
        assert_eq!(lone_esc_wait(false), Duration::from_millis(100));
        assert_eq!(lone_esc_wait(true), Duration::from_millis(500));
    }
}
