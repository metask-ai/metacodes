use std::io;
use std::io::BufWriter;
use std::io::Stdout;
use std::io::Write;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;
use std::time::Instant;

use crossterm::cursor::Hide;
use crossterm::queue;
use crossterm::terminal::BeginSynchronizedUpdate;
use crossterm::terminal::EndSynchronizedUpdate;
use ratatui::Terminal;
use ratatui::backend::CrosstermBackend;
use ratatui::layout::Rect;

use super::Effect;
use super::Event;
use super::UiState;
use super::dispatch;
use crate::composer::Composer;
use crate::demo::Script;
use crate::term::TermGuard;
use crate::term::TermOptions;
use crate::view;

const FRAME_WINDOW: Duration = Duration::from_millis(16);

pub struct RunOptions {
    pub script: Script,
    pub auto_interval: Option<Duration>,
    pub probe_kitty: bool,
}

enum Incoming {
    Term(crossterm::event::Event),
    Advance,
    InputClosed,
}

type Backend = CrosstermBackend<BufWriter<Stdout>>;

pub fn run(options: RunOptions) -> io::Result<()> {
    let guard = TermGuard::enter(TermOptions {
        probe_kitty: options.probe_kitty,
    })?;
    let backend = CrosstermBackend::new(BufWriter::with_capacity(64 * 1024, io::stdout()));
    let mut terminal = Terminal::new(backend)?;
    let size = terminal.size()?;
    let mut state = UiState::new(options.script, size.width, size.height);

    let (tx, rx) = mpsc::channel::<Incoming>();
    spawn_input_thread(tx.clone());
    if let Some(interval) = options.auto_interval {
        spawn_ticker(tx, interval);
    }

    draw(&mut terminal, &state, false)?;
    let mut last_frame = Instant::now();
    let mut dirty = false;
    let mut clear_pending = false;
    let mut quit = false;

    while !quit {
        let now = Instant::now();
        let mut timeout = Duration::from_millis(500);
        if dirty {
            timeout = timeout.min((last_frame + FRAME_WINDOW).saturating_duration_since(now));
        }
        if state.composer.burst_pending() {
            timeout = timeout.min(Composer::flush_delay());
        }
        let incoming = match rx.recv_timeout(timeout) {
            Ok(msg) => Some(msg),
            Err(mpsc::RecvTimeoutError::Timeout) => None,
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        };
        let event = match incoming {
            Some(Incoming::Term(ev)) => translate(ev),
            Some(Incoming::Advance) => Some(Event::Advance),
            Some(Incoming::InputClosed) => break,
            None => Some(Event::Tick),
        };
        if let Some(event) = event {
            for effect in dispatch(&mut state, event, Instant::now()) {
                match effect {
                    Effect::Redraw => dirty = true,
                    Effect::ClearAndRedraw => {
                        dirty = true;
                        clear_pending = true;
                    }
                    Effect::WriteStderr(text) => write_stderr_from_thread(text),
                    Effect::Panic => panic!("demo script requested a panic"),
                    Effect::Quit => quit = true,
                }
            }
        }
        if dirty && !quit && Instant::now() >= last_frame + FRAME_WINDOW {
            draw(&mut terminal, &state, clear_pending)?;
            last_frame = Instant::now();
            dirty = false;
            clear_pending = false;
        }
    }

    let width = state.width;
    drop(terminal);
    guard.leave()?;
    print_transcript(&state, width)
}

fn draw(terminal: &mut Terminal<Backend>, state: &UiState, clear: bool) -> io::Result<()> {
    queue!(terminal.backend_mut(), BeginSynchronizedUpdate, Hide)?;
    if clear {
        let size = terminal.size()?;
        terminal.resize(Rect::new(0, 0, size.width, size.height))?;
    }
    terminal.draw(|frame| view::render(state, frame))?;
    queue!(terminal.backend_mut(), EndSynchronizedUpdate)?;
    terminal.backend_mut().flush()
}

fn translate(ev: crossterm::event::Event) -> Option<Event> {
    use crossterm::event::Event as Ce;
    match ev {
        Ce::Key(key) => Some(Event::Key(key)),
        Ce::Paste(text) => Some(Event::Paste(text)),
        Ce::Resize(w, h) => Some(Event::Resize(w, h)),
        Ce::FocusGained | Ce::FocusLost | Ce::Mouse(_) => None,
    }
}

fn spawn_input_thread(tx: mpsc::Sender<Incoming>) {
    thread::spawn(move || {
        loop {
            match crossterm::event::read() {
                Ok(ev) => {
                    if tx.send(Incoming::Term(ev)).is_err() {
                        return;
                    }
                }
                Err(_) => {
                    let _ = tx.send(Incoming::InputClosed);
                    return;
                }
            }
        }
    });
}

fn spawn_ticker(tx: mpsc::Sender<Incoming>, interval: Duration) {
    thread::spawn(move || {
        loop {
            thread::sleep(interval);
            if tx.send(Incoming::Advance).is_err() {
                return;
            }
        }
    });
}

fn write_stderr_from_thread(text: String) {
    let handle = thread::spawn(move || {
        let mut err = io::stderr().lock();
        let _ = writeln!(err, "{text}");
        let _ = err.flush();
    });
    let _ = handle.join();
}

fn print_transcript(state: &UiState, width: u16) -> io::Result<()> {
    let mut out = io::stdout().lock();
    for line in state.transcript.plain_lines(width) {
        writeln!(out, "{}", line.trim_end())?;
    }
    out.flush()
}
