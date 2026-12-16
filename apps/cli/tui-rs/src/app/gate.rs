use std::time::Duration;
use std::time::Instant;

use crossterm::event::KeyEvent;

pub const QUIET: Duration = Duration::from_millis(400);
pub const PASTE_GAP: Duration = Duration::from_millis(10);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Timing {
    pub quiet: Duration,
    pub paste_gap: Option<Duration>,
}

impl Timing {
    pub const INTERACTIVE: Timing = Timing {
        quiet: QUIET,
        paste_gap: Some(PASTE_GAP),
    };
    pub const IMMEDIATE: Timing = Timing {
        quiet: Duration::ZERO,
        paste_gap: None,
    };
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Gate {
    pub timing: Timing,
    last_input: Option<Instant>,
    open: bool,
    held: Option<(KeyEvent, Instant)>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Admit {
    Refused,
    Held,
    Burst,
    Key(KeyEvent),
}

impl Gate {
    pub fn new(timing: Timing) -> Self {
        Self {
            timing,
            last_input: None,
            open: false,
            held: None,
        }
    }

    pub fn shown(&mut self, now: Instant) {
        if !self.open {
            self.last_input = Some(now);
        }
    }

    pub fn admits(&mut self, now: Instant) -> bool {
        if !self.open {
            let last = self.last_input.unwrap_or(now);
            self.open = now.saturating_duration_since(last) >= self.timing.quiet;
        }
        self.last_input = Some(now);
        self.open
    }

    pub fn close(&mut self, now: Instant) {
        self.open = false;
        self.held = None;
        self.last_input = Some(now);
    }

    pub fn is_open(&self) -> bool {
        self.open
    }

    pub fn key(&mut self, key: KeyEvent, now: Instant) -> Admit {
        if let Some((_, at)) = self.held.take() {
            let gap = self.timing.paste_gap.unwrap_or(Duration::ZERO);
            if now.saturating_duration_since(at) <= gap {
                self.close(now);
                return Admit::Burst;
            }
        }
        if !self.admits(now) {
            return Admit::Refused;
        }
        if self.timing.paste_gap.is_some() {
            self.held = Some((key, now));
            return Admit::Held;
        }
        Admit::Key(key)
    }

    pub fn release(&mut self, now: Instant) -> Option<KeyEvent> {
        let gap = self.timing.paste_gap?;
        let (key, at) = self.held?;
        if now.saturating_duration_since(at) > gap {
            self.held = None;
            return Some(key);
        }
        None
    }

    pub fn take_held(&mut self) -> Option<KeyEvent> {
        self.held.take().map(|(key, _)| key)
    }

    pub fn holding(&self) -> bool {
        self.held.is_some()
    }

    pub fn release_delay(&self) -> Option<Duration> {
        let gap = self.timing.paste_gap?;
        self.held.map(|_| gap + Duration::from_millis(1))
    }
}
