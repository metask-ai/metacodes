use std::io;
use std::io::BufWriter;
use std::io::Stdout;
use std::io::Write;
use std::sync::Arc;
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
use crate::kernel::Kernel;
use crate::kernel::KernelMsg;
use crate::kernel::KernelSink;
use crate::term::TermGuard;
use crate::term::TermOptions;
use crate::view;

const FRAME_WINDOW: Duration = Duration::from_millis(16);
const SPINNER_TICK: Duration = Duration::from_millis(100);
pub const TEST_MARKS_ENV: &str = "METACODES_TUI_TEST_MARKS";

pub struct RunOptions {
    pub auto_interval: Option<Duration>,
    pub probe_kitty: bool,
    pub debug_keys: bool,
}

enum Incoming {
    Term(crossterm::event::Event),
    Kernel(KernelMsg),
    Advance,
    InputClosed,
}

type Backend = CrosstermBackend<BufWriter<Stdout>>;

struct Marks {
    enabled: bool,
    frames: u64,
}

pub fn run<K, F>(options: RunOptions, make_kernel: F) -> io::Result<()>
where
    K: Kernel,
    F: FnOnce(KernelSink) -> Result<K, String>,
{
    let (tx, rx) = mpsc::channel::<Incoming>();
    let kernel_tx = tx.clone();
    let sink: KernelSink = Arc::new(move |msg| {
        let _ = kernel_tx.send(Incoming::Kernel(msg));
    });
    let mut kernel = make_kernel(sink).map_err(io::Error::other)?;

    let guard = TermGuard::enter(TermOptions {
        probe_kitty: options.probe_kitty,
    })?;
    let backend = CrosstermBackend::new(BufWriter::with_capacity(64 * 1024, io::stdout()));
    let mut terminal = Terminal::new(backend)?;
    let size = terminal.size()?;
    let mut state = UiState::new(kernel.session_info(), size.width, size.height);
    state.debug_keys = options.debug_keys;
    state.shift_newline = guard.kitty_enabled() && std::env::var_os("TMUX").is_none();
    state.verb_seed = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    let mut marks = Marks {
        enabled: std::env::var_os(TEST_MARKS_ENV).is_some(),
        frames: 0,
    };
    if marks.enabled {
        state.verb_seed = 0;
    }

    spawn_input_thread(tx.clone());
    if let Some(interval) = options.auto_interval {
        spawn_ticker(tx, interval);
    } else {
        drop(tx);
    }

    draw(&mut terminal, &state, false, &mut marks, &kernel)?;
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
        if state.is_generating() {
            timeout = timeout.min(SPINNER_TICK);
        }
        if let Some(p) = state.press {
            let expiry = (p.at + super::DOUBLE_PRESS).saturating_duration_since(now);
            timeout = timeout.min(expiry + Duration::from_millis(1));
        }
        let mut batch = Vec::new();
        match rx.recv_timeout(timeout) {
            Ok(msg) => batch.push(msg),
            Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
        if batch.is_empty() {
            for effect in dispatch(&mut state, Event::Tick, Instant::now()) {
                apply(
                    effect,
                    &mut kernel,
                    &mut dirty,
                    &mut clear_pending,
                    &mut quit,
                );
            }
        }
        let mut closed = false;
        while !batch.is_empty() {
            for incoming in std::mem::take(&mut batch) {
                let event = match incoming {
                    Incoming::Term(ev) => translate(ev),
                    Incoming::Kernel(msg) => Some(Event::Kernel(msg)),
                    Incoming::Advance => {
                        kernel.debug_advance();
                        dirty = true;
                        None
                    }
                    Incoming::InputClosed => {
                        closed = true;
                        None
                    }
                };
                if let Some(event) = event {
                    for effect in dispatch(&mut state, event, Instant::now()) {
                        apply(
                            effect,
                            &mut kernel,
                            &mut dirty,
                            &mut clear_pending,
                            &mut quit,
                        );
                    }
                }
                if quit {
                    break;
                }
            }
            if quit {
                break;
            }
            while let Ok(msg) = rx.try_recv() {
                batch.push(msg);
            }
        }
        if closed {
            break;
        }
        if dirty && !quit && Instant::now() >= last_frame + FRAME_WINDOW {
            draw(&mut terminal, &state, clear_pending, &mut marks, &kernel)?;
            last_frame = Instant::now();
            dirty = false;
            clear_pending = false;
        }
    }

    if state.is_generating() {
        kernel.abort();
    }
    let width = state.width;
    drop(terminal);
    guard.leave()?;
    print_transcript(&state, width)
}

fn apply<K: Kernel>(
    effect: Effect,
    kernel: &mut K,
    dirty: &mut bool,
    clear_pending: &mut bool,
    quit: &mut bool,
) {
    match effect {
        Effect::Redraw => *dirty = true,
        Effect::ClearAndRedraw => {
            *dirty = true;
            *clear_pending = true;
        }
        Effect::Quit => *quit = true,
        Effect::RunInput(text) => {
            if let Err(err) = kernel.run_input(&text) {
                write_stderr_from_thread(format!("metacodes-tui: run failed: {err}"));
            }
        }
        Effect::Abort => kernel.abort(),
        Effect::Answer(response) => kernel.answer(response),
        Effect::NewSession => {
            let _ = kernel.new_session();
        }
        Effect::KernelAdvance => {
            kernel.debug_advance();
        }
        Effect::WriteStderr(text) => write_stderr_from_thread(text),
        Effect::Panic => panic!("demo script requested a panic"),
    }
}

fn draw<K: Kernel>(
    terminal: &mut Terminal<Backend>,
    state: &UiState,
    clear: bool,
    marks: &mut Marks,
    kernel: &K,
) -> io::Result<()> {
    queue!(terminal.backend_mut(), BeginSynchronizedUpdate, Hide)?;
    if clear {
        let size = terminal.size()?;
        terminal.resize(Rect::new(0, 0, size.width, size.height))?;
    }
    terminal.draw(|frame| view::render(state, frame))?;
    if marks.enabled {
        marks.frames += 1;
        let follow = if state.transcript.is_following() {
            "follow"
        } else {
            "scrolled"
        };
        let phase = if state.dialog.is_some() {
            "dialog"
        } else if state.is_generating() {
            "generating"
        } else {
            "input"
        };
        write!(
            terminal.backend_mut(),
            "\x1b]7717;frame={};steps={};size={}x{};body={};{};{}\x07",
            marks.frames,
            kernel.debug_steps(),
            state.width,
            state.height,
            view::layout(state).transcript.height,
            follow,
            phase
        )?;
    }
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
