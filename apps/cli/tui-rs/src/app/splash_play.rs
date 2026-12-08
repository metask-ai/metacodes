use std::io;
use std::io::Write;
use std::time::Duration;
use std::time::Instant;

use crossterm::cursor::Hide;
use crossterm::event::Event;
use crossterm::event::KeyEventKind;
use crossterm::queue;
use crossterm::terminal::BeginSynchronizedUpdate;
use crossterm::terminal::EndSynchronizedUpdate;
use ratatui::Terminal;
use ratatui::backend::Backend;
use ratatui::text::Line;

use crate::transcript::Cell;
use crate::transcript::Logical;
use crate::transcript::Wrap;
use crate::view::splash::DURATION;
use crate::view::splash::FRAME;
use crate::view::splash::Layout;
use crate::view::splash::Splash;
use crate::view::splash::SplashStyle;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    Completed,
    SkippedByKey,
    Resized,
}

pub trait Clock {
    fn now(&mut self) -> Duration;
    fn wait_key(&mut self, until: Duration) -> bool;
    fn size(&mut self) -> Option<(u16, u16)>;
}

pub trait Input {
    fn key_within(&mut self, wait: Duration) -> bool;
    fn take_typed(&mut self) -> Vec<Event>;
}

pub struct Readable(pub fn(Duration) -> bool);

impl Input for Readable {
    fn key_within(&mut self, wait: Duration) -> bool {
        (self.0)(wait)
    }

    fn take_typed(&mut self) -> Vec<Event> {
        Vec::new()
    }
}

pub struct KeyPresses<S> {
    next: S,
    typed: Vec<Event>,
}

impl<S: FnMut(Duration) -> Option<Event>> KeyPresses<S> {
    pub fn new(next: S) -> Self {
        Self {
            next,
            typed: Vec::new(),
        }
    }
}

impl<S: FnMut(Duration) -> Option<Event>> Input for KeyPresses<S> {
    fn key_within(&mut self, wait: Duration) -> bool {
        let deadline = Instant::now() + wait;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            match (self.next)(left) {
                None => return false,
                Some(event) if is_typed(&event) => {
                    self.typed.push(event);
                    return true;
                }
                Some(_) if left.is_zero() => return false,
                Some(_) => {}
            }
        }
    }

    fn take_typed(&mut self) -> Vec<Event> {
        std::mem::take(&mut self.typed)
    }
}

fn is_typed(event: &Event) -> bool {
    match event {
        Event::Key(key) => key.kind == KeyEventKind::Press,
        Event::Paste(_) => true,
        Event::FocusGained | Event::FocusLost | Event::Mouse(_) | Event::Resize(..) => false,
    }
}

#[cfg(unix)]
pub type Platform = Readable;

#[cfg(not(unix))]
pub type Platform = KeyPresses<fn(Duration) -> Option<Event>>;

#[cfg(unix)]
fn platform_input() -> Platform {
    Readable(stdin_readable)
}

#[cfg(not(unix))]
fn platform_input() -> Platform {
    KeyPresses::new(next_console_event)
}

pub struct RealClock<I = Platform> {
    start: Instant,
    stop: Option<std::sync::Arc<std::sync::atomic::AtomicBool>>,
    input: I,
}

impl RealClock<Platform> {
    pub fn new() -> Self {
        Self {
            start: Instant::now(),
            stop: None,
            input: platform_input(),
        }
    }

    pub fn stoppable(stop: std::sync::Arc<std::sync::atomic::AtomicBool>) -> Self {
        Self::with_input(stop, platform_input())
    }
}

impl<I: Input> RealClock<I> {
    pub fn with_input(stop: std::sync::Arc<std::sync::atomic::AtomicBool>, input: I) -> Self {
        Self {
            start: Instant::now(),
            stop: Some(stop),
            input,
        }
    }

    pub fn take_typed(&mut self) -> Vec<Event> {
        self.input.take_typed()
    }

    fn stopped(&self) -> bool {
        self.stop
            .as_ref()
            .is_some_and(|s| s.load(std::sync::atomic::Ordering::SeqCst))
    }
}

impl Default for RealClock<Platform> {
    fn default() -> Self {
        Self::new()
    }
}

impl<I: Input> Clock for RealClock<I> {
    fn now(&mut self) -> Duration {
        self.start.elapsed()
    }

    fn wait_key(&mut self, until: Duration) -> bool {
        if self.stopped() {
            return true;
        }
        let left = until.saturating_sub(self.start.elapsed());
        self.input.key_within(left) || self.stopped()
    }

    fn size(&mut self) -> Option<(u16, u16)> {
        crossterm::terminal::size().ok()
    }
}

#[cfg(unix)]
fn stdin_readable(wait: Duration) -> bool {
    let mut fds = libc::pollfd {
        fd: 0,
        events: libc::POLLIN,
        revents: 0,
    };
    let ms = wait.as_millis().min(1000) as libc::c_int;
    unsafe { libc::poll(&mut fds, 1, ms) > 0 }
}

#[cfg(not(unix))]
fn next_console_event(wait: Duration) -> Option<Event> {
    match crossterm::event::poll(wait) {
        Ok(true) => crossterm::event::read().ok(),
        _ => None,
    }
}

pub fn play<B: Backend<Error = io::Error> + Write>(
    terminal: &mut Terminal<B>,
    layout: Layout,
    style: SplashStyle,
    seed: u64,
    clock: &mut dyn Clock,
) -> io::Result<(Outcome, Option<Vec<Line<'static>>>)> {
    let size = (layout.cols, clock.size().map_or(0, |s| s.1));
    let mut sp = Splash::new(layout, style, seed);
    let mut frames: u32 = 0;
    let outcome = loop {
        let t = clock.now().as_secs_f32();
        if t >= DURATION {
            break Outcome::Completed;
        }
        if clock.size() != Some(size) {
            break Outcome::Resized;
        }
        sp.advance_to(t);
        sp.compose(t, frames);
        draw(terminal, &sp.lines())?;
        frames += 1;
        if clock.wait_key(FRAME * frames) {
            break Outcome::SkippedByKey;
        }
    };
    if outcome == Outcome::Resized || clock.size() != Some(size) {
        return Ok((Outcome::Resized, None));
    }
    sp.compose_final();
    let lines = sp.lines();
    draw(terminal, &lines)?;
    Ok((outcome, Some(lines)))
}

fn draw<B: Backend<Error = io::Error> + Write>(
    terminal: &mut Terminal<B>,
    lines: &[Line<'static>],
) -> io::Result<()> {
    queue!(terminal.backend_mut(), BeginSynchronizedUpdate, Hide)?;
    terminal.draw(|frame| {
        let area = frame.area();
        let buf = frame.buffer_mut();
        for (row, line) in lines.iter().enumerate() {
            if row as u16 >= area.height {
                break;
            }
            buf.set_line(0, row as u16, line, area.width);
        }
    })?;
    queue!(terminal.backend_mut(), EndSynchronizedUpdate)?;
    Write::flush(terminal.backend_mut())
}

pub fn wordmark_cell(lines: Vec<Line<'static>>) -> Cell {
    let text = lines
        .iter()
        .map(|l| l.to_string())
        .collect::<Vec<_>>()
        .join("\n");
    let logical = lines
        .into_iter()
        .map(|l| Logical::spans("", "", Default::default(), l.spans, Wrap::None))
        .collect();
    let mut cell = Cell::lines(logical);
    cell.text = text;
    cell
}
