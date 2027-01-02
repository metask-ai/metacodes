use std::collections::VecDeque;
use std::io;
use std::io::BufWriter;
use std::io::IsTerminal;
use std::io::Stdout;
use std::io::Write;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::AtomicUsize;
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;
use std::time::Instant;

use crossterm::cursor::Hide;
use crossterm::queue;
use crossterm::terminal::BeginSynchronizedUpdate;
use crossterm::terminal::EndSynchronizedUpdate;
use ratatui::Terminal;
use ratatui::layout::Rect;

use super::Effect;
use super::Event;
use super::UiState;
use super::dispatch;
use crate::composer::Composer;
use crate::kernel::CoreEvent;
use crate::kernel::Kernel;
use crate::kernel::KernelMsg;
use crate::kernel::KernelSink;
use crate::kernel::share_steps::ExitClock;
use crate::term::TermGuard;
use crate::term::TermOptions;
use crate::term::title;
use crate::view;

#[cfg(unix)]
const HANGUP: i32 = libc::SIGHUP;
#[cfg(not(unix))]
const HANGUP: i32 = 1;
const FRAME_WINDOW: Duration = Duration::from_millis(16);
const SPINNER_TICK: Duration = Duration::from_millis(100);
const CALLBACK_PANICKED: &str = "a kernel callback panicked; the session ended";
pub const TEST_MARKS_ENV: &str = "METACODES_TUI_TEST_MARKS";

pub struct RunOptions {
    pub auto_interval: Option<Duration>,
    pub probe_kitty: bool,
    pub debug_keys: bool,
    pub verbose: bool,
    pub state_dir: Option<String>,
    pub sessions_dir: Option<String>,
    pub state_root: Option<std::path::PathBuf>,
    pub preview: u64,
    pub no_theme: bool,
    pub cli_permissions: super::settings::CliPermissions,
    pub add_dirs: Vec<String>,
    pub newline: Option<crate::term::newline::Newline>,
    pub first_choice_allowed: bool,
    pub recovered: Option<String>,
}

enum Incoming {
    Term(crossterm::event::Event, Instant),
    Kernel(KernelMsg),
    Clipboard(crate::term::clipboard::CopyUpdate),
    Advance(Arc<AtomicUsize>),
    InputClosed,
    Ending,
}

type Backend = crate::term::backend::RowBackend<BufWriter<Stdout>>;

struct Marks {
    enabled: bool,
    frames: u64,
    keep_snapshot: bool,
    snapshot: Option<ratatui::buffer::Buffer>,
    joints: Vec<super::terminal::Joint>,
    complex: Vec<(u16, String)>,
    keys: Vec<String>,
}

pub fn run<K, F>(options: RunOptions, make_kernel: F) -> io::Result<()>
where
    K: Kernel,
    F: FnOnce(KernelSink) -> Result<K, String>,
{
    let cap = crate::view::color::detect(&crate::view::color::ColorEnv::from_process(
        io::stdout().is_terminal(),
    ));
    crate::view::color::set_capability(cap);
    let variant = startup_variant(options.no_theme);
    let mut suggestion = match std::env::current_dir() {
        Ok(cwd) if io::stdout().is_terminal() => super::startup::SuggestionGit::start(&cwd),
        _ => super::startup::SuggestionGit::off(),
    };
    let (tx, rx) = mpsc::channel::<Incoming>();
    let kernel_tx = tx.clone();
    let sink: KernelSink = Arc::new(move |msg| {
        let _ = kernel_tx.send(Incoming::Kernel(msg));
    });
    let stdin_tty = io::stdin().is_terminal();
    let term_name = std::env::var("TERM").ok();
    if !super::lines::draws_tui(stdin_tty, term_name.as_deref()) {
        let kernel = make_kernel(sink).map_err(io::Error::other)?;
        return run_line_mode(kernel, &options, rx, variant, cap, &mut suggestion);
    }
    let term_env = crate::term::env::TerminalEnv::from_process();
    crate::text::markdown::set_link_host(term_env.link_host());
    let mouse_wanted = term_env.mouse_allowed()
        && options
            .state_root
            .as_deref()
            .and_then(crate::view::theme::persisted_mouse)
            .unwrap_or(true);
    let no_probe = std::env::var_os(NO_PROBE_ENV).is_some();
    let keyboard = match term_env.keyboard_policy() {
        _ if !options.probe_kitty => crate::term::env::KeyboardPolicy::Disable,
        crate::term::env::KeyboardPolicy::Probe if no_probe => {
            crate::term::env::KeyboardPolicy::Disable
        }
        policy => policy,
    };
    let titles_enabled = title::enabled(
        io::stdout().is_terminal(),
        std::env::var_os(title::DISABLE_ENV).is_some(),
    );
    let mut guard = match TermGuard::enter(TermOptions {
        keyboard,
        probe_background: wants_background_probe(variant, cap, no_probe),
        mouse: mouse_wanted,
        title: titles_enabled,
        focus: term_env.reports_focus(),
    }) {
        Ok(guard) => guard,
        Err(_) => {
            crate::term::restore();
            let _ = crossterm::terminal::disable_raw_mode();
            let kernel = make_kernel(sink).map_err(io::Error::other)?;
            return run_line_mode(kernel, &options, rx, variant, cap, &mut suggestion);
        }
    };
    if crate::term::ended_by().is_some() {
        super::startup::stop_running_git();
        return guard.leave();
    }
    if term_env.inside_tmux() {
        crate::term::clipboard::ask_tmux_in_background();
    }
    let language = crate::l10n::chosen(options.state_root.as_deref());
    crate::l10n::set(language.lang);
    let backend = Backend::new(BufWriter::with_capacity(64 * 1024, io::stdout()));
    let mut terminal = Terminal::new(backend)?;
    let settled = settle_variant(variant, guard.background());
    let size = terminal.size()?;
    let (shown, started) = alongside(
        |startup: Startup| {
            let mut clock = super::splash_play::RealClock::stoppable(startup.stop);
            let queued = clock.queued().len();
            let played = play_startup_splash(&mut terminal, &options, settled, cap, &mut clock);
            let typed = clock.take_typed();
            if let Ok(Some(played)) = &played {
                let elapsed = super::splash_play::Clock::now(&mut clock);
                crate::term::console_log::record(|| {
                    super::splash_play::outcome_line(played, elapsed, queued, &typed)
                });
            }
            let wordmark = played.map(|played| played.and_then(|played| played.wordmark));
            match wait_for_start(&startup.done, typed, &mut next_term_event) {
                Waited::Ready(held) => (wordmark, held),
                Waited::Interrupted => interrupt(),
                Waited::Ending => {
                    super::startup::stop_running_git();
                    let _ = terminal.backend_mut().flush();
                    crate::term::restore();
                    (wordmark, Vec::new())
                }
            }
        },
        || {
            let mut kernel = make_kernel(sink)?;
            let mut state = if crate::term::ended_by().is_some() {
                UiState::new(kernel.session_info(), size.width, size.height)
            } else {
                prepare_state(
                    &mut kernel,
                    &options,
                    size.width,
                    size.height,
                    &mut suggestion,
                )
            };
            if crate::term::ended_by().is_none() {
                super::settings::show_unenforced_rules_warning(&mut state);
            }
            Ok::<_, String>((kernel, state))
        },
    );
    let (wordmark, held) = shown;
    let (mut kernel, mut state) = started.map_err(io::Error::other)?;
    if crate::term::ended_by().is_some() {
        return leave_after_startup_signal(kernel, state, terminal, guard, &rx);
    }
    let wordmark = wordmark?;
    let settled_size = terminal.size()?;
    state.width = settled_size.width;
    state.height = settled_size.height;
    state.theme = crate::view::theme::Theme::new(settled, cap);
    if let Some(refused) = &language.refused {
        state
            .transcript
            .push(crate::transcript::CellKind::ResultWarn, refused);
    }
    if let Some(lines) = wordmark {
        state
            .transcript
            .prepend_cell(super::splash_play::wordmark_cell(lines));
    }
    let history_path = options
        .state_root
        .as_ref()
        .map(|root| root.join(crate::composer::history::FILE_NAME));
    state.transcript_on = kernel.state_root().is_some();
    state.kitty = guard.kitty_enabled();
    state.ctrl_enter_works = term_env.ctrl_enter_distinct(guard.kitty_enabled());
    state.mouse = guard.mouse_enabled();
    state.right_click_pastes = guard.mouse_enabled() && term_env.pastes_natively();
    state.local_windows_clipboard = term_env.pastes_natively();
    state.debug_keys = options.debug_keys;
    state.verbose = options.verbose;
    state.in_tmux = term_env.inside_tmux();
    state.hyperlinks = true;
    state.newline = crate::term::newline::NewlineHint {
        handed: options.newline,
        shift_enter_works: term_env.shift_enter_newline(guard.kitty_enabled()),
        first_message_sent: false,
    };
    state.verb_seed = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    let mut marks = Marks {
        enabled: std::env::var_os(TEST_MARKS_ENV).is_some(),
        frames: 0,
        keep_snapshot: state.mouse,
        snapshot: None,
        joints: Vec::new(),
        complex: Vec::new(),
        keys: Vec::new(),
    };
    if marks.enabled {
        state.verb_seed = 0;
    } else {
        state.verb_clock = true;
    }
    state.cron_poll = true;
    state.share.on = kernel.begin_sharing();

    let startup_text = guard.take_startup_text();
    if !startup_text.is_empty() {
        let fx = dispatch(&mut state, Event::Paste(startup_text), Instant::now());
        let mut ignored = Pending::default();
        apply_all(&mut state, fx, &mut kernel, &mut ignored);
    }
    let mut pending = Pending::default();
    if let Some(picker) = &state.resume_picker {
        kernel.start_all_sessions_list(picker.list_seq, &picker.request());
    }
    if state.share.on
        && let Some(target) = kernel.startup_target()
    {
        let fx = super::attach::start_up(&mut state, target);
        apply_all(&mut state, fx, &mut kernel, &mut pending);
    }
    crate::term::install_continue_handler();
    let ending = tx.clone();
    crate::term::spawn_ending_watch(move || {
        let _ = ending.send(Incoming::Ending);
    });
    spawn_input_thread(tx.clone(), held);
    let clipboard_tx = tx.clone();
    let mut clipboard = (!term_env.windows).then(|| {
        crate::term::clipboard::CopyWorker::new(move |update| {
            let _ = clipboard_tx.send(Incoming::Clipboard(update));
        })
    });
    let _ticker = match options.auto_interval {
        Some(interval) => Some(spawn_ticker(tx, interval)),
        None => {
            drop(tx);
            None
        }
    };

    if crate::term::ended_by().is_some() {
        return leave_after_startup_signal(kernel, state, terminal, guard, &rx);
    }

    let home = crate::kernel::home_dir();
    let mut titles = Titles {
        enabled: titles_enabled,
        dir: dir_label_for_run(&state.info.cwd, home.as_deref()),
        last: None,
    };
    titles.write(&mut terminal, title::SAVE)?;
    titles.update(&mut terminal, &state)?;
    draw(&mut terminal, &state, false, &mut marks, &kernel)?;
    let mut last_frame = Instant::now();
    let mut history_sync = HistorySync::new(state.history_gen, &state.history);

    crate::term::defer_panic_message(true);
    let mut tick_at: Option<Instant> = None;
    let mut queued: VecDeque<Incoming> = VecDeque::new();
    let looped = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> io::Result<()> {
        while !pending.quit && crate::term::ended_by().is_none() && !crate::term::caught_panic() {
            let now = Instant::now();
            let mut timeout = Duration::from_millis(500);
            if pending.dirty {
                timeout = timeout.min((last_frame + FRAME_WINDOW).saturating_duration_since(now));
            }
            if state.composer.burst_pending() {
                timeout = timeout.min(Composer::flush_delay());
            }
            if state.is_generating() {
                timeout = timeout.min(SPINNER_TICK);
            } else if state.auto_title_pending {
                timeout = timeout.min(super::AUTO_TITLE_POLL_INTERVAL);
            }
            if state.share.working() {
                timeout = timeout.min(SPINNER_TICK);
            }
            for gate in [&state.gate, &state.share.gate] {
                if let Some(delay) = gate.release_delay() {
                    timeout = timeout.min(delay);
                }
            }
            if let Some(p) = state.press {
                let expiry = (p.at + super::DOUBLE_PRESS).saturating_duration_since(now);
                timeout = timeout.min(expiry + Duration::from_millis(1));
            }
            let due = tick_at.map_or(now + timeout, |at| at.min(now + timeout));
            tick_at = Some(due);
            if queued.is_empty() {
                match rx.recv_timeout(due.saturating_duration_since(now)) {
                    Ok(msg) => queued.push_back(msg),
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }
            let mut pump = LoopPump {
                rx: &rx,
                state: &mut state,
                kernel: &mut kernel,
                pending: &mut pending,
                last_frame,
                focus_reported: guard.focus_reported(),
                keys: marks.enabled.then_some(&mut marks.keys),
            };
            match pump_round(&mut pump, &mut queued, due) {
                Round::Closed => {
                    persist_history(history_path.as_deref(), &state, &mut history_sync, false);
                    break;
                }
                Round::Ticked => tick_at = None,
                Round::Open => {}
            }
            for bytes in std::mem::take(&mut pending.clipboard_output) {
                terminal.backend_mut().write_all(&bytes)?;
                terminal.backend_mut().flush()?;
            }
            persist_history(history_path.as_deref(), &state, &mut history_sync, false);
            if crate::term::take_continued() {
                if guard.reconcile()? {
                    titles.write(&mut terminal, title::SAVE)?;
                }
                titles.forget();
                pending.dirty = true;
                pending.urgent = true;
                pending.clear = true;
            }
            for job in std::mem::take(&mut pending.jobs) {
                let suspends = matches!(job, Effect::Suspend);
                if suspends {
                    titles.write(&mut terminal, title::RESTORE)?;
                }
                let event = run_terminal_job(
                    &job,
                    &mut terminal,
                    &guard,
                    &marks,
                    &term_env,
                    clipboard.as_ref(),
                )?;
                if suspends {
                    titles.write(&mut terminal, title::SAVE)?;
                    titles.forget();
                    pending.dirty = true;
                    pending.urgent = true;
                    pending.clear = true;
                }
                finish_terminal_job(&mut state, &job, event, &mut kernel, &mut pending);
                follow_size(&mut state, &mut kernel, &mut pending);
            }
            persist_history(history_path.as_deref(), &state, &mut history_sync, false);
            follow_size(&mut state, &mut kernel, &mut pending);
            if !pending.quit && frame_due(&pending, state.is_generating(), last_frame.elapsed()) {
                let next_dir = dir_label_for_run(&state.info.cwd, home.as_deref());
                if titles.dir != next_dir {
                    titles.dir = next_dir;
                    titles.forget();
                }
                titles.update(&mut terminal, &state)?;
                state.hold_activity();
                draw(&mut terminal, &state, pending.clear, &mut marks, &kernel)?;
                last_frame = Instant::now();
                pending.dirty = false;
                pending.urgent = false;
                pending.clear = false;
            }
            if !pending.quit && !pending.after_frame.is_empty() {
                let fx = std::mem::take(&mut pending.after_frame);
                apply_all(&mut state, fx, &mut kernel, &mut pending);
                persist_history(history_path.as_deref(), &state, &mut history_sync, false);
            }
        }
        Ok(())
    }));
    if let Some(clipboard) = clipboard.as_mut() {
        clipboard.shutdown();
    }
    crate::term::defer_panic_message(false);
    match looped {
        Ok(result) => result?,
        Err(payload) => {
            crate::term::restore();
            let _ = print_transcript(&state, state.width);
            crate::term::print_deferred_panic();
            std::panic::resume_unwind(payload);
        }
    }

    if state.is_generating() {
        kernel.abort();
    }
    let ended = crate::term::ended_by().is_some();
    let clock = super::attach::exit_clock(ended, cfg!(windows));
    let mut patience = Patience {
        forced: state.forced_exit,
        ..Patience::default()
    };
    let mut saving_shown = false;
    let unsaved =
        super::attach::leave_timed(&mut state, &mut kernel, &clock, &mut |state, wait| {
            if state.share.saving && !std::mem::replace(&mut saving_shown, true) {
                let _ = terminal.draw(|frame| view::render(state, frame));
            }
            patience.ran_out(&rx, &clock, wait, cfg!(windows))
        });
    persist_history(history_path.as_deref(), &state, &mut history_sync, true);
    let width = state.width;
    let hung_up = crate::term::ended_by() == Some(HANGUP);
    let restored = titles.write(&mut terminal, title::RESTORE);
    drop(terminal);
    let left = guard.leave();
    if state.share.turn_at_risk {
        crate::entry::write_stderr(&format!("{}\n", super::share_text::TURN_AT_RISK));
    }
    left?;
    if hung_up {
        return Ok(());
    }
    restored?;
    print_transcript(&state, width)?;
    if let Some(note) = super::teamwork::exit_note(&state) {
        print!("{note}");
    }
    if let Some(warning) = unsaved {
        println!("{warning}");
    }
    if io::stdout().is_terminal()
        && let Some(target) = kernel.resume_hint_target()
    {
        let dim = crate::view::color::capability() != crate::view::color::ColorCapability::None;
        eprint!(
            "{}",
            resume_hint(
                &target,
                options.state_dir.as_deref(),
                options.sessions_dir.as_deref(),
                dim,
            )
        );
    }
    if crate::term::caught_panic() {
        crate::term::print_deferred_panic();
        return Err(io::Error::other(CALLBACK_PANICKED));
    }
    Ok(())
}

fn leave_after_startup_signal<K: Kernel>(
    mut kernel: K,
    mut state: UiState,
    terminal: Terminal<Backend>,
    guard: TermGuard,
    rx: &mpsc::Receiver<Incoming>,
) -> io::Result<()> {
    super::startup::stop_running_git();
    kernel.abort();
    let clock = super::attach::exit_clock(true, cfg!(windows));
    let mut patience = Patience::default();
    let _ = super::attach::leave_timed(&mut state, &mut kernel, &clock, &mut |_state, wait| {
        patience.ran_out(rx, &clock, wait, cfg!(windows))
    });
    drop(terminal);
    guard.leave()
}

#[derive(Default)]
struct Patience {
    closed_at: Option<Instant>,
    forced: bool,
}

impl Patience {
    fn ran_out(
        &mut self,
        rx: &mpsc::Receiver<Incoming>,
        clock: &ExitClock,
        wait: Duration,
        on_windows: bool,
    ) -> bool {
        if self.forced {
            return true;
        }
        match rx.recv_timeout(wait) {
            Ok(Incoming::Term(crossterm::event::Event::Key(key), _)) => {
                if key.kind == crossterm::event::KeyEventKind::Press
                    && key.code == crossterm::event::KeyCode::Char('c')
                    && key
                        .modifiers
                        .contains(crossterm::event::KeyModifiers::CONTROL)
                {
                    return true;
                }
            }
            Ok(Incoming::InputClosed | Incoming::Ending) => {
                self.closed_at.get_or_insert_with(Instant::now);
            }
            Ok(Incoming::Kernel(
                KernelMsg::Event(_)
                | KernelMsg::RunEnded(_)
                | KernelMsg::Compacted(_)
                | KernelMsg::ShellDone(_),
            )) => clock.progressed(),
            Ok(_) | Err(mpsc::RecvTimeoutError::Timeout) => {}
            Err(mpsc::RecvTimeoutError::Disconnected) => std::thread::sleep(wait),
        }
        on_windows
            && self
                .closed_at
                .is_some_and(|at| at.elapsed() >= super::attach::CLOSED_WINDOW_WAIT)
    }
}

struct HistorySync {
    saved_gen: u64,
    attempted_gen: Option<u64>,
    synced: Vec<String>,
    disabled: bool,
}

impl HistorySync {
    fn new(saved_gen: u64, synced: &[String]) -> Self {
        Self {
            saved_gen,
            attempted_gen: None,
            synced: synced.to_vec(),
            disabled: false,
        }
    }
}

fn persist_history(
    path: Option<&std::path::Path>,
    state: &UiState,
    sync: &mut HistorySync,
    force: bool,
) {
    persist_history_with(
        path,
        state.history_gen,
        &state.history,
        sync,
        force,
        crate::composer::history::merge_and_save,
    );
}

fn persist_history_with<F>(
    path: Option<&std::path::Path>,
    history_gen: u64,
    history: &[String],
    sync: &mut HistorySync,
    force: bool,
    save: F,
) where
    F: FnOnce(&std::path::Path, &[String]) -> io::Result<()>,
{
    if sync.disabled || history_gen == sync.saved_gen {
        return;
    }
    if !force && sync.attempted_gen == Some(history_gen) {
        return;
    }
    sync.attempted_gen = Some(history_gen);
    match path {
        Some(path) => {
            let added = crate::composer::history::added_since(&sync.synced, history);
            if added.is_empty() {
                sync.saved_gen = history_gen;
                sync.synced = history.to_vec();
                return;
            }
            match save(path, added) {
                Ok(()) => {
                    sync.saved_gen = history_gen;
                    sync.synced = history.to_vec();
                }
                Err(err) => {
                    if crate::composer::history::should_stop_retrying(&err) {
                        sync.disabled = true;
                    }
                }
            }
        }
        None => {
            sync.saved_gen = history_gen;
            sync.synced = history.to_vec();
        }
    }
}

pub fn seed_resumed_context<K: Kernel + ?Sized>(state: &mut UiState, kernel: &mut K) {
    if let Some(reading) = super::calls::describe_context(kernel) {
        state.adopt_context(reading);
    }
}

pub fn prepare_state<K: Kernel>(
    kernel: &mut K,
    options: &RunOptions,
    width: u16,
    height: u16,
    suggestion: &mut super::startup::SuggestionGit,
) -> UiState {
    let mut state = UiState::new(kernel.session_info(), width, height);
    let saved = kernel.saved_messages();
    let history_path = options
        .state_root
        .as_ref()
        .map(|root| root.join(crate::composer::history::FILE_NAME));
    if let Some(path) = &history_path {
        state.history = crate::composer::history::load(path);
    }
    state.state_root = options.state_root.clone();
    state.preview = options.preview;
    state.permission_places = super::settings::PermissionPlaces::discover(
        std::path::Path::new(&state.info.cwd),
        crate::kernel::home_dir(),
    )
    .with_cli(options.cli_permissions.clone());
    state.additional_dirs = options.add_dirs.clone();
    state.cli_additional_dirs = options.add_dirs.clone();
    state.offer_in_use = kernel.current_offer();
    state.failure_route = kernel.failure_route();
    if let Some(route) = kernel.route_summary() {
        state.route_provider = Some(route.provider_name.clone());
        state.route_endpoint = Some(route.endpoint.clone());
        state.credential_label = Some(route.origin.label().to_string());
        state.metask_sign_in = route.origin == crate::route::credentials::Origin::MetaskSignIn;
        state.effort = route.effort.clone();
        let key = super::model_picker::ModelKey::new(route.provider, route.model);
        if let Some(effort) = &route.effort {
            state.remembered_efforts.insert(key.clone(), effort.clone());
        }
        state.route_model = Some(key);
    }
    state.start_model_source = kernel.start_model_source();
    state.has_endpoint_override = kernel.has_endpoint_override();
    if let Ok(json) = kernel.model_offers() {
        super::reports::adopt_offers(&mut state, &json);
        let reconcile = super::reports::reconcile_current_offer(&mut state);
        if !reconcile.is_empty() {
            let mut ignored = Pending::default();
            apply_all(&mut state, reconcile, kernel, &mut ignored);
        }
    }
    super::openrouter::at_start(&mut state, kernel);
    let startup_fx = super::startup_effects(&state);
    if !startup_fx.is_empty() {
        let fx = super::prepare_startup_effects(&mut state, startup_fx);
        let mut ignored = Pending::default();
        apply_all(&mut state, fx, kernel, &mut ignored);
    }
    if let Ok(crate::kernel::Reply::Json(status)) = kernel.call(&crate::kernel::Call::Json(
        crate::kernel::Slot::AuthStatus,
        String::new(),
    )) {
        let v: serde_json::Value = serde_json::from_str(&status).unwrap_or_default();
        state.slash_rows = super::login::menu_rows(&v);
        if super::metask::first_choice_due(state.info.model_choice_pending, &v)
            && options.first_choice_allowed
        {
            let fx = super::metask::open_first_choice(&mut state);
            let mut ignored = Pending::default();
            apply_all(&mut state, fx, kernel, &mut ignored);
        }
    }
    let home = crate::kernel::home_dir();
    if let Some(request) = super::skills::catalog_request(
        &state.info.cwd,
        home.as_deref(),
        state.state_root.as_deref(),
    ) {
        let bound = kernel
            .call(&crate::kernel::Call::Json(
                crate::kernel::Slot::SkillBind,
                request,
            ))
            .and_then(|reply| match reply {
                crate::kernel::Reply::Json(json) => Ok(json),
                _ => Err("InvalidResponse".to_string()),
            });
        let fx = super::skills::bound(&mut state, bound);
        let mut ignored = Pending::default();
        apply_all(&mut state, fx, kernel, &mut ignored);
    }
    state.transcript_on = kernel.state_root().is_some();
    state.verbose = options.verbose;
    for notice in state.info.notices.clone() {
        state
            .transcript
            .push(crate::transcript::CellKind::ResultWarn, &notice);
    }
    if let Some(text) = options.recovered.as_deref() {
        super::startup::push_recovered_notice(&mut state, text);
    }
    if let Some(root) = state.state_root.as_deref() {
        for text in super::startup::ignored_config_notices(root) {
            state
                .transcript
                .push(crate::transcript::CellKind::ResultWarn, &text);
        }
        if let Some(text) = super::startup::models_toml_legacy_notice(root) {
            state
                .transcript
                .push(crate::transcript::CellKind::ResultWarn, &text);
        }
    }
    if super::startup::starts_unconfigured(&state) {
        super::startup::push_first_start_notice(&mut state);
    }
    let opens_later = kernel.startup_target().is_some();
    let resumed = !opens_later && (!saved.is_empty() || kernel.resume_id().is_some());
    if resumed {
        super::replay(&mut state, &saved);
        state.transcript.push(
            crate::transcript::CellKind::Notice,
            &super::resumed_summary(saved.len()),
        );
        state.transcript.scroll_to_bottom();
        seed_resumed_context(&mut state, kernel);
        if let Ok(crate::kernel::Reply::Json(json)) =
            kernel.call(&crate::kernel::Call::Goal(crate::kernel::GoalCall::Get))
        {
            state.goal_status = super::goal::decode(&json).map(|g| g.status);
        }
        let entry = super::sessions::current_entry(kernel);
        state.auto_title_ever_armed = !entry.as_ref().is_some_and(|e| e.untitled());
        if let Some(title) = entry.as_ref().and_then(super::sessions::session_title) {
            state.session_title = Some(title);
        }
    } else if let Some(failed) = kernel.failed_start() {
        super::sessions::choose_after_failed_start(&mut state, kernel, &failed);
    } else if kernel.wants_resume_picker() {
        super::sessions::open_initial_picker(&mut state, kernel);
    }
    if let Some(out) = suggestion.take(super::startup::SUGGESTION_WAIT)
        && !resumed
        && !opens_later
    {
        super::startup::push_suggestion(&mut state, &out);
    }
    state
}

pub const NO_PICKER_HERE: &str = "error: --resume: this terminal cannot show the session list. Run --resume \"<title>\" to name the session.";

fn run_line_mode<K: Kernel>(
    mut kernel: K,
    options: &RunOptions,
    rx: mpsc::Receiver<Incoming>,
    variant: crate::view::theme::Variant,
    cap: crate::view::color::ColorCapability,
    suggestion: &mut super::startup::SuggestionGit,
) -> io::Result<()> {
    let stdout_tty = io::stdout().is_terminal();
    let width = if stdout_tty {
        crossterm::terminal::size().map(|(w, _)| w).unwrap_or(80)
    } else {
        80
    };
    crate::term::own_lines();
    kernel.open_startup_target().map_err(io::Error::other)?;
    if let Some(failed) = kernel.failed_start() {
        return Err(io::Error::other(failed.refusal()));
    }
    if kernel.wants_resume_picker() {
        return Err(io::Error::other(NO_PICKER_HERE));
    }
    let mut state = prepare_state(&mut kernel, options, width, 24, suggestion);
    if let Some(text) = state
        .state_root
        .as_deref()
        .and_then(super::settings::unenforced_rules_warning)
    {
        crate::entry::write_stderr(&format!("warning: {text}\n"));
    }
    state.theme = crate::view::theme::Theme::new(variant, cap);
    let mut out = io::stdout().lock();
    let mut input = line_input()?;
    let mut queue = match super::answer_queue::AnswerQueue::from_env(std::env::var_os(
        super::answer_queue::ENV,
    )) {
        Some(Ok(queue)) => Some(queue),
        Some(Err(why)) => {
            eprintln!("warning: {why}");
            None
        }
        None => None,
    };
    let mut notes = io::stderr();
    let mut mode = super::lines::LineMode::new(&mut state, &mut kernel, width);
    if let Some(queue) = queue.as_mut() {
        mode = mode.answering(queue, &mut notes);
    }
    mode.banner(stdout_tty, &mut out)?;
    let mut queued: VecDeque<KernelMsg> = VecDeque::new();
    let mut recv = |wait: Duration| {
        if crate::term::take_interrupt() {
            return super::lines::Recv::Interrupted;
        }
        if queued.is_empty() {
            loop {
                match rx.recv_timeout(wait) {
                    Ok(Incoming::Kernel(msg)) => {
                        queued.push_back(msg);
                        break;
                    }
                    Ok(_) => continue,
                    Err(mpsc::RecvTimeoutError::Timeout) => return super::lines::Recv::Timeout,
                    Err(mpsc::RecvTimeoutError::Disconnected) => {
                        return super::lines::Recv::Closed;
                    }
                }
            }
        }
        for _ in 0..TAKE_LIMIT {
            if crate::term::take_interrupt() {
                return super::lines::Recv::Interrupted;
            }
            if queued.len() > 1 {
                break;
            }
            let Ok(Incoming::Kernel(next)) = rx.try_recv() else {
                break;
            };
            if let Some(back) = queued.back_mut()
                && let Some(next) = join_chunk(back, next)
            {
                queued.push_back(next);
            }
        }
        match queued.pop_front() {
            Some(msg) => super::lines::Recv::Msg(msg),
            None => super::lines::Recv::Timeout,
        }
    };
    let ended = mode.run(input.as_mut(), &mut out, &mut recv)?;
    if state.is_generating() {
        kernel.abort();
    }
    if ended == super::lines::Ended::Interrupted {
        drop(out);
        drop(kernel);
        interrupt();
    }
    Ok(())
}

#[cfg(windows)]
fn line_input() -> io::Result<Box<dyn super::lines::LineInput>> {
    let input =
        super::lines::Interruptible::spawn(|| io::stdin().lock(), crate::term::take_interrupt)?;
    Ok(Box::new(input))
}

#[cfg(not(windows))]
fn line_input() -> io::Result<Box<dyn super::lines::LineInput>> {
    Ok(Box::new(io::stdin().lock()))
}

#[derive(Clone, Default)]
pub struct Startup {
    pub stop: Arc<std::sync::atomic::AtomicBool>,
    pub done: Arc<std::sync::atomic::AtomicBool>,
}

#[derive(Debug, PartialEq)]
pub enum Waited {
    Ready(Vec<crossterm::event::Event>),
    Interrupted,
    Ending,
}

pub fn wait_for_start(
    done: &std::sync::atomic::AtomicBool,
    typed: Vec<crossterm::event::Event>,
    next: &mut dyn FnMut(std::time::Duration) -> Option<crossterm::event::Event>,
) -> Waited {
    let mut typed = typed.into_iter();
    let mut held = Vec::new();
    if crate::term::ended_by().is_some() {
        return Waited::Ending;
    }
    while !done.load(std::sync::atomic::Ordering::SeqCst) {
        if crate::term::ended_by().is_some() {
            return Waited::Ending;
        }
        match typed
            .next()
            .or_else(|| next(std::time::Duration::from_millis(50)))
        {
            Some(crossterm::event::Event::Key(key))
                if key.code == crossterm::event::KeyCode::Char('c')
                    && key
                        .modifiers
                        .contains(crossterm::event::KeyModifiers::CONTROL)
                    && key.kind != crossterm::event::KeyEventKind::Release =>
            {
                return Waited::Interrupted;
            }
            Some(event) => held.push(event),
            None => {}
        }
    }
    if crate::term::ended_by().is_some() {
        return Waited::Ending;
    }
    held.extend(typed);
    Waited::Ready(held)
}

fn next_term_event(wait: std::time::Duration) -> Option<crossterm::event::Event> {
    match crossterm::event::poll(wait) {
        Ok(true) => crossterm::event::read().ok(),
        _ => None,
    }
}

fn interrupt() -> ! {
    super::startup::stop_running_git();
    crate::term::restore();
    #[cfg(windows)]
    crate::term::console::restore();
    #[cfg(unix)]
    unsafe {
        libc::signal(libc::SIGINT, libc::SIG_DFL);
        libc::raise(libc::SIGINT);
    }
    std::process::exit(130)
}

pub fn alongside<S, R, E>(
    splash: impl FnOnce(Startup) -> S + Send,
    start: impl FnOnce() -> Result<R, E>,
) -> (S, Result<R, E>)
where
    S: Send,
{
    let startup = Startup::default();
    let for_splash = startup.clone();
    std::thread::scope(|scope| {
        let playing = scope.spawn(move || splash(for_splash));
        let started = start();
        if started.is_err() {
            startup
                .stop
                .store(true, std::sync::atomic::Ordering::SeqCst);
        }
        startup
            .done
            .store(true, std::sync::atomic::Ordering::SeqCst);
        let shown = match playing.join() {
            Ok(shown) => shown,
            Err(panic) => std::panic::resume_unwind(panic),
        };
        (shown, started)
    })
}

fn play_startup_splash(
    terminal: &mut Terminal<Backend>,
    options: &RunOptions,
    variant: crate::view::theme::Variant,
    cap: crate::view::color::ColorCapability,
    clock: &mut super::splash_play::RealClock,
) -> io::Result<Option<super::splash_play::Played>> {
    use crate::view::splash;
    let gate = splash::Gate {
        stdin_tty: io::stdin().is_terminal(),
        stdout_tty: io::stdout().is_terminal(),
        env_disabled: std::env::var_os(splash::DISABLE_ENV).is_some(),
        config: options
            .state_root
            .as_deref()
            .and_then(crate::view::theme::persisted_startup_animation),
        term_dumb: std::env::var("TERM").is_ok_and(|t| t == "dumb"),
        size: crossterm::terminal::size().ok(),
    };
    let layout = match splash::decide(gate) {
        Ok(layout) => layout,
        Err(skip) => {
            crate::term::console_log::record(|| format!("splash skipped reason={skip:?}"));
            return Ok(None);
        }
    };
    let seed = if std::env::var_os(TEST_MARKS_ENV).is_some() {
        0
    } else {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos() as u64)
            .unwrap_or(0)
    };
    super::splash_play::play(
        terminal,
        layout,
        splash::style_for(variant, cap),
        seed,
        clock,
    )
    .map(Some)
}

pub const NO_PROBE_ENV: &str = "METACODES_NO_PROBE";

pub fn startup_variant(no_theme: bool) -> crate::view::theme::Variant {
    use crate::view::theme::Variant;
    if no_theme {
        Variant::Monochrome
    } else {
        Variant::Auto
    }
}

pub fn wants_background_probe(
    variant: crate::view::theme::Variant,
    cap: crate::view::color::ColorCapability,
    no_probe: bool,
) -> bool {
    !no_probe
        && variant == crate::view::theme::Variant::Auto
        && cap != crate::view::color::ColorCapability::None
}

pub fn settle_variant(
    variant: crate::view::theme::Variant,
    background: Option<(u8, u8, u8)>,
) -> crate::view::theme::Variant {
    use crate::view::theme::Variant;
    match (variant, background) {
        (Variant::Auto, Some((r, g, b))) if crate::view::theme::is_light(r, g, b) => Variant::Light,
        (Variant::Auto, Some(_)) => Variant::Dark,
        (other, _) => other,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HintShell {
    Posix,
    Windows,
}

impl HintShell {
    pub const HOST: Self = if cfg!(windows) {
        Self::Windows
    } else {
        Self::Posix
    };
}

pub const RESUME_FALLBACK_NOTE: &str =
    "This title cannot be quoted for every Windows shell; pick the session from the list.";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResumeCommand {
    pub command: String,
    pub fallback: bool,
}

pub fn resume_command(
    shell: HintShell,
    target_label: &str,
    state_dir: Option<&str>,
    sessions_dir: Option<&str>,
) -> Option<ResumeCommand> {
    let mut command = "metacodes".to_string();
    for (flag, dir) in [("--state-dir", state_dir), ("--sessions-dir", sessions_dir)] {
        if let Some(dir) = dir {
            command.push(' ');
            command.push_str(flag);
            command.push(' ');
            command.push_str(&shell_word(shell, dir)?);
        }
    }
    let quoted = if target_label.is_empty() {
        None
    } else {
        quoted_label(shell, target_label)
    };
    let fallback = !target_label.is_empty() && quoted.is_none();
    match quoted {
        None => command.push_str(" --resume"),
        Some(label) if target_label.starts_with('-') => {
            command.push_str(" --resume=");
            command.push_str(&label);
        }
        Some(label) => {
            command.push_str(" --resume ");
            command.push_str(&label);
        }
    }
    Some(ResumeCommand { command, fallback })
}

pub fn resume_hint(
    target_label: &str,
    state_dir: Option<&str>,
    sessions_dir: Option<&str>,
    dim: bool,
) -> String {
    resume_hint_for(HintShell::HOST, target_label, state_dir, sessions_dir, dim)
}

pub fn resume_hint_for(
    shell: HintShell,
    target_label: &str,
    state_dir: Option<&str>,
    sessions_dir: Option<&str>,
    dim: bool,
) -> String {
    let Some(resume) = resume_command(shell, target_label, state_dir, sessions_dir) else {
        return String::new();
    };
    let (on, off) = if dim {
        ("\x1b[2m", "\x1b[0m")
    } else {
        ("", "")
    };
    let mut out = format!(
        "\n{on}{}{off}\n{on}{}{off}\n",
        crate::l10n::exit_resume_with(),
        resume.command
    );
    if resume.fallback {
        out.push_str(&format!("{on}{RESUME_FALLBACK_NOTE}{off}\n"));
    }
    out
}

fn quoted_label(shell: HintShell, label: &str) -> Option<String> {
    match shell {
        HintShell::Posix => Some(single_quoted(label)),
        HintShell::Windows => double_quoted(label),
    }
}

fn single_quoted(word: &str) -> String {
    format!("'{}'", word.replace('\'', "'\\''"))
}

fn double_quoted(word: &str) -> Option<String> {
    let unsafe_char = |c: char| c.is_control() || "\"$`%!^\u{201C}\u{201D}\u{201E}".contains(c);
    if word.chars().any(unsafe_char) || word.ends_with('\\') {
        return None;
    }
    Some(format!("\"{word}\""))
}

fn shell_word(shell: HintShell, word: &str) -> Option<String> {
    let extra: &[u8] = match shell {
        HintShell::Posix => b"/._-+,:@%=",
        HintShell::Windows => b"/\\._-+,:@=",
    };
    let bare = !word.is_empty()
        && word
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || extra.contains(&c));
    if bare {
        return Some(word.to_string());
    }
    quoted_label(shell, word)
}

fn dir_label_for_run(cwd: &str, home: Option<&std::path::Path>) -> String {
    if let Some(home) = home
        && let Ok(cwd_real) = crate::kernel::real_path(std::path::Path::new(cwd))
        && let Ok(home_real) = crate::kernel::real_path(home)
        && let (Some(cwd_str), Some(home_str)) = (cwd_real.to_str(), home_real.to_str())
        && title::dir_label_for(cwd_str, Some(home_str)) == "~"
    {
        return "~".to_string();
    }
    title::dir_label_for(cwd, home.and_then(|p| p.to_str())).to_string()
}

struct Titles {
    enabled: bool,
    dir: String,
    last: Option<String>,
}

impl Titles {
    fn write(&self, terminal: &mut Terminal<Backend>, bytes: &str) -> io::Result<()> {
        if !self.enabled {
            return Ok(());
        }
        let out = terminal.backend_mut();
        out.write_all(bytes.as_bytes())?;
        out.flush()
    }

    fn forget(&mut self) {
        self.last = None;
    }

    fn due(
        &mut self,
        session_title: Option<&str>,
        phase: title::Phase,
        read_only: bool,
    ) -> Option<String> {
        let title = title::compose_for_sanitized(&self.dir, session_title, phase);
        let seq = title::osc_sequence(&title::marked(&title, read_only))?;
        if self.last.as_deref() == Some(seq.as_str()) {
            return None;
        }
        self.last = Some(seq.clone());
        Some(seq)
    }

    fn update(&mut self, terminal: &mut Terminal<Backend>, state: &UiState) -> io::Result<()> {
        match self.due(
            state.session_title.as_deref(),
            title_phase(state),
            state.share.read_only(),
        ) {
            Some(seq) => self.write(terminal, &seq),
            None => Ok(()),
        }
    }
}

#[cfg(test)]
mod titles_tests {
    use super::Titles;
    use crate::term::title::Phase;

    fn titles() -> Titles {
        Titles {
            enabled: true,
            dir: "metacodes".into(),
            last: None,
        }
    }

    #[test]
    fn the_title_is_written_again_after_a_resume() {
        let mut t = titles();
        assert!(t.due(None, Phase::ActionRequired, false).is_some());
        assert!(t.due(None, Phase::ActionRequired, false).is_none());
        t.forget();
        assert!(t.due(None, Phase::ActionRequired, false).is_some());
    }

    #[test]
    fn the_title_is_written_again_when_the_session_title_changes() {
        let mut t = titles();
        assert_eq!(
            t.due(None, Phase::Idle, false).as_deref(),
            Some("\x1b]0;metacodes metacodes\x07")
        );
        assert!(t.due(None, Phase::Idle, false).is_none());
        assert_eq!(
            t.due(Some("first prompt"), Phase::Idle, false).as_deref(),
            Some("\x1b]0;first prompt · metacodes\x07")
        );
        assert!(t.due(Some("first prompt"), Phase::Idle, false).is_none());
        assert_eq!(
            t.due(Some("renamed"), Phase::Idle, false).as_deref(),
            Some("\x1b]0;renamed · metacodes\x07")
        );
        assert_eq!(
            t.due(Some("renamed"), Phase::Working, false).as_deref(),
            Some("\x1b]0;✳ renamed · metacodes\x07")
        );
        assert_eq!(
            t.due(Some("renamed"), Phase::ActionRequired, false)
                .as_deref(),
            Some("\x1b]0;● renamed · metacodes\x07")
        );
        assert_eq!(
            t.due(None, Phase::Idle, false).as_deref(),
            Some("\x1b]0;metacodes metacodes\x07")
        );
    }

    #[test]
    fn the_title_is_marked_while_the_session_is_read_only() {
        let mut t = titles();
        assert_eq!(
            t.due(Some("work"), Phase::Idle, true).as_deref(),
            Some("\x1b]0;[read-only] work · metacodes\x07")
        );
        assert_eq!(
            t.due(Some("work"), Phase::Idle, false).as_deref(),
            Some("\x1b]0;work · metacodes\x07")
        );
    }

    #[cfg(unix)]
    #[test]
    fn dir_label_for_run_matches_symlinked_home() {
        let dir = tempfile::tempdir().unwrap();
        let real_home = dir.path().join("real-home");
        let link_home = dir.path().join("link-home");
        let other = dir.path().join("real-proj");
        let link_proj = dir.path().join("link-proj");
        std::fs::create_dir(&real_home).unwrap();
        std::fs::create_dir(&other).unwrap();
        std::os::unix::fs::symlink(&real_home, &link_home).unwrap();
        std::os::unix::fs::symlink(&other, &link_proj).unwrap();

        let real_home_str = real_home.to_str().unwrap();
        let link_proj_str = link_proj.to_str().unwrap();
        assert_eq!(
            super::dir_label_for_run(real_home_str, Some(&link_home)),
            "~"
        );
        assert_eq!(
            super::dir_label_for_run(link_proj_str, Some(&link_home)),
            "link-proj"
        );
    }
}

pub fn title_phase(state: &UiState) -> title::Phase {
    if state.dialog.is_some() {
        title::Phase::ActionRequired
    } else if state.is_generating() {
        title::Phase::Working
    } else {
        title::Phase::Idle
    }
}

#[derive(Default)]
pub struct Pending {
    pub dirty: bool,
    pub urgent: bool,
    pub clear: bool,
    pub quit: bool,
    pub jobs: Vec<Effect>,
    pub after_frame: Vec<Effect>,
    pub clipboard_output: Vec<Vec<u8>>,
}

pub fn job_needs_clear(job: &Effect) -> bool {
    matches!(job, Effect::Suspend | Effect::ExternalEdit { .. })
}

pub fn finish_terminal_job<K: Kernel>(
    state: &mut UiState,
    job: &Effect,
    event: Option<Event>,
    kernel: &mut K,
    pending: &mut Pending,
) {
    let editor_ran = !matches!(
        event,
        Some(Event::Edited {
            outcome: super::terminal::EditOutcome::NoEditor,
            ..
        })
    );
    if let Some(event) = event {
        let fx = dispatch(state, event, Instant::now());
        apply_all(state, fx, kernel, pending);
    }
    pending.dirty = true;
    pending.urgent = true;
    if job_needs_clear(job) && editor_ran {
        pending.clear = true;
    }
}

pub fn frame_due(pending: &Pending, generating: bool, since_last: Duration) -> bool {
    pending.dirty && (pending.urgent || !generating || since_last >= FRAME_WINDOW)
}

pub fn apply_all<K: Kernel>(
    state: &mut UiState,
    effects: Vec<Effect>,
    kernel: &mut K,
    pending: &mut Pending,
) {
    let mut queue = effects;
    while !queue.is_empty() {
        let mut next = Vec::new();
        for effect in queue {
            match super::attach::admit(state, kernel, effect) {
                Ok(effect) => {
                    if let Some(event) = apply(state, effect, kernel, pending) {
                        next.extend(dispatch(state, event, Instant::now()));
                    }
                    if let Some(bound) = kernel.take_rebound_skills() {
                        next.extend(dispatch(state, Event::SkillsBound(bound), Instant::now()));
                    }
                }
                Err(fx) => next.extend(fx),
            }
        }
        queue = next;
    }
    kernel.set_pending_input(state.queued.iter().any(|q| !q.sent));
}

fn run_failed(started: Result<(), String>) -> Option<Event> {
    let err = started.err()?;
    Some(Event::Kernel(crate::kernel::KernelMsg::RunEnded(
        crate::kernel::RunEnd::new(crate::kernel::RunOutcome::Failed, Some(err)),
    )))
}

fn apply<K: Kernel>(
    state: &mut UiState,
    effect: Effect,
    kernel: &mut K,
    pending: &mut Pending,
) -> Option<Event> {
    let Pending {
        dirty,
        urgent,
        clear: clear_pending,
        quit,
        jobs,
        after_frame,
        clipboard_output: _,
    } = pending;
    match effect {
        Effect::Redraw => *dirty = true,
        Effect::AfterFrame(inner) => {
            after_frame.push(*inner);
            *dirty = true;
            *urgent = true;
        }
        Effect::RedrawNow => {
            *dirty = true;
            *urgent = true;
        }
        Effect::ClearAndRedraw => {
            *dirty = true;
            *clear_pending = true;
        }
        Effect::Quit => *quit = true,
        Effect::RunInput(text) => {
            super::calls::prepare_turn(state, kernel);
            return run_failed(kernel.run_input(&text));
        }
        Effect::RunMacro(text) => {
            super::calls::prepare_turn(state, kernel);
            return run_failed(kernel.run_macro(&text));
        }
        Effect::SubmitInput { local, text } => {
            if state.info.unbound.is_none()
                && let Some(url) = state.route_endpoint.clone()
            {
                super::proxy_notice::note_outbound_url(state, &url);
            }
            return Some(super::oversize::submitted(
                local,
                kernel.submit_input(&text),
            ));
        }
        Effect::SetPermissionMode(mode) => {
            let result = kernel.set_permission_mode(&mode);
            return Some(Event::PermissionModeSet { mode, result });
        }
        Effect::PersistAllowRule { places, rule } => {
            let result = super::settings::add_allow_rule(&places, &rule)
                .map(|p| p.display().to_string())
                .map_err(|e| e.to_string());
            return Some(Event::AllowRulePersisted(result));
        }
        Effect::FetchAgentOutput(id) => {
            let text = kernel.agent_output(&id);
            return Some(Event::AgentOutput { id, text });
        }
        Effect::StopAgent { id, desc } => {
            let result = kernel.cancel_agent(&id);
            return Some(Event::AgentStopped { desc, result });
        }
        Effect::Kernel(ask) => {
            if super::calls::starts_turn(&ask) {
                super::calls::prepare_turn(state, kernel);
            }
            return Some(super::calls::perform(kernel, ask));
        }
        Effect::LoadOffers => {
            let listed = kernel.model_offers();
            return Some(Event::Offers(listed, kernel.readiness()));
        }
        Effect::SelectOffer(commit) => {
            let result = kernel
                .select_offer(&commit)
                .map(|()| super::calls::bound_route(&*kernel));
            return Some(Event::ModelSelected { commit, result });
        }
        Effect::UpdatePermissionRules { places, session } => {
            let rules = super::settings::merged(&places, &session);
            return Some(Event::PermissionRulesUpdated(
                kernel.update_permission_rules(&rules),
            ));
        }
        Effect::RunShell(command) => {
            if let Err(err) = kernel.start_shell(&command) {
                return Some(Event::ShellDone(Err(err)));
            }
        }
        Effect::Feedback(job) => return super::feedback::perform(kernel, job),
        Effect::TerminalSetup(args) => {
            let mut full = vec!["terminal-setup".to_string()];
            full.extend(args);
            let root = kernel.state_root();
            let result = crate::kernel::run_cli(kernel, &full, root.as_deref());
            return Some(Event::TerminalSetupDone(result));
        }
        Effect::AskNewlineState => {
            let root = kernel.state_root();
            return Some(Event::NewlineState(
                crate::commands::terminal_setup::newline_state(kernel, root.as_deref()),
            ));
        }
        Effect::Abort => kernel.abort(),
        Effect::Answer(response) => kernel.answer(response),
        Effect::NewSession => return Some(Event::SessionCleared(kernel.new_session())),
        Effect::ListAllSessions { seq, query } => {
            kernel.start_all_sessions_list(seq, &query);
        }
        Effect::SwitchFolder {
            folder,
            folder_label,
            target,
        } => {
            return Some(super::calls::perform_switch_folder(
                state,
                kernel,
                &folder,
                folder_label,
                target,
            ));
        }
        Effect::PollEvents => {
            let _ = kernel.poll_events();
        }
        Effect::TakeDue => return Some(Event::CronDue(kernel.take_due())),
        Effect::StopWakeup => {
            return Some(Event::WakeupStopped(crate::kernel::stop_wakeup(kernel)));
        }
        Effect::MarkUnbound(why) => kernel.mark_unbound(&why),
        Effect::OpenUrl(url) => super::terminal::open_url(&url),
        Effect::RunFinished => return super::calls::finish_run(kernel),
        Effect::InterviewFinished => kernel.interview_finished(),
        Effect::CompactFinished => kernel.compact_finished(),
        Effect::ShellFinished => kernel.shell_finished(),
        Effect::RefreshOpenRouter(trigger) => {
            let started = kernel.refresh_openrouter(trigger.when());
            return Some(Event::OpenRouterStarted(started));
        }
        Effect::RefreshOffers => {
            super::calls::prepare_offers_refresh(state, kernel);
            return Some(Event::OffersAsked(kernel.refresh_offers()));
        }
        Effect::KillBackground => {
            return Some(Event::BackgroundKilled(kernel.kill_background_jobs()));
        }
        Effect::KernelAdvance => {
            kernel.debug_advance();
        }
        Effect::Share(act) => return super::attach::perform(kernel, act),
        Effect::RefreshTasks => return kernel.list_tasks().map(Event::TaskList),
        Effect::WriteStderr(text) => write_stderr_from_thread(text),
        Effect::Panic => panic!("demo script requested a panic"),
        Effect::Suspend
        | Effect::ExternalEdit { .. }
        | Effect::CopySelection(_)
        | Effect::CopyText(_)
        | Effect::PasteClipboard => jobs.push(effect),
    }
    None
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
    let mut complex = Vec::new();
    let mut snapshot = None;
    let keep = marks.keep_snapshot;
    terminal.draw(|frame| {
        view::render(state, frame);
        complex = view::complex_rows(frame.buffer_mut());
        if keep {
            snapshot = Some(frame.buffer_mut().clone());
        }
    })?;
    if !clear && complex != marks.complex {
        let size = terminal.size()?;
        terminal.resize(Rect::new(0, 0, size.width, size.height))?;
        terminal.draw(|frame| view::render(state, frame))?;
    }
    marks.complex = complex;
    if keep {
        marks.joints = view::soft_wraps(state);
    }
    marks.snapshot = snapshot;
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
        for key in marks.keys.drain(..) {
            write!(terminal.backend_mut(), "\x1b]7718;{key}\x07")?;
        }
    }
    queue!(terminal.backend_mut(), EndSynchronizedUpdate)?;
    terminal.backend_mut().flush()
}

fn follow_size<K: Kernel>(state: &mut UiState, kernel: &mut K, pending: &mut Pending) {
    let Ok((w, h)) = crossterm::terminal::size() else {
        return;
    };
    if w == 0 || h == 0 || (w, h) == (state.width, state.height) {
        return;
    }
    let fx = dispatch(state, Event::Resize(w, h), Instant::now());
    apply_all(state, fx, kernel, pending);
}

pub fn translate(
    ev: crossterm::event::Event,
    focus_reported: bool,
    window: impl FnOnce() -> io::Result<(u16, u16)>,
) -> Option<Event> {
    use crossterm::event::Event as Ce;
    match ev {
        Ce::Key(key) => Some(Event::Key(crate::term::input::erase_key(
            key,
            crate::term::erase(),
        ))),
        Ce::Paste(text) => Some(Event::Paste(text)),
        Ce::Resize(w, h) => {
            let (w, h) = window()
                .ok()
                .filter(|&(w, h)| w > 0 && h > 0)
                .unwrap_or((w, h));
            Some(Event::Resize(w, h))
        }
        Ce::Mouse(m) => Some(Event::Mouse(m)),
        Ce::FocusGained if focus_reported => Some(Event::Focus(true)),
        Ce::FocusLost if focus_reported => Some(Event::Focus(false)),
        Ce::FocusGained | Ce::FocusLost => None,
    }
}

fn key_mark(key: &crossterm::event::KeyEvent) -> String {
    use crossterm::event::KeyModifiers;
    let mut mark = String::new();
    for (modifier, name) in [
        (KeyModifiers::CONTROL, "ctrl+"),
        (KeyModifiers::ALT, "alt+"),
        (KeyModifiers::SHIFT, "shift+"),
    ] {
        if key.modifiers.contains(modifier) {
            mark.push_str(name);
        }
    }
    mark.push_str(&format!("{:?}", key.code));
    mark
}

fn spawn_input_thread(tx: mpsc::Sender<Incoming>, held: Vec<crossterm::event::Event>) {
    crate::term::input::spawn(held, move |read| match read {
        crate::term::input::Read::Event(ev) => tx.send(Incoming::Term(ev, Instant::now())).is_ok(),
        crate::term::input::Read::Closed => {
            let _ = tx.send(Incoming::InputClosed);
            false
        }
    });
}

fn run_terminal_job(
    job: &Effect,
    terminal: &mut Terminal<Backend>,
    guard: &TermGuard,
    marks: &Marks,
    env: &crate::term::env::TerminalEnv,
    clipboard: Option<&crate::term::clipboard::CopyWorker>,
) -> io::Result<Option<Event>> {
    match job {
        Effect::Suspend => {
            crate::term::input::pause();
            terminal.backend_mut().flush()?;
            let result = guard.suspend();
            crate::term::input::resume();
            result?;
            Ok(None)
        }
        Effect::ExternalEdit { target, text } => {
            if super::terminal::editor_command().is_none() {
                return Ok(Some(Event::Edited {
                    target: target.clone(),
                    outcome: super::terminal::EditOutcome::NoEditor,
                }));
            }
            crate::term::input::pause();
            terminal.backend_mut().flush()?;
            guard.lend();
            let outcome = super::terminal::run_editor(target, text);
            let back = guard.take_back();
            crate::term::input::resume();
            back?;
            Ok(Some(Event::Edited {
                target: target.clone(),
                outcome,
            }))
        }
        Effect::CopyText(text) => {
            if env.windows {
                let notice = crate::term::clipboard::copy(text, env, terminal.backend_mut());
                return Ok(Some(Event::Copied(notice)));
            }
            clipboard
                .expect("clipboard worker is running")
                .copy(text.clone(), env.clone());
            Ok(None)
        }
        Effect::CopySelection(sel) => {
            let Some(buffer) = &marks.snapshot else {
                return Ok(None);
            };
            let text = super::terminal::selected_text(buffer, sel, &marks.joints);
            if text.is_empty() {
                return Ok(None);
            }
            if env.windows {
                let notice = crate::term::clipboard::copy(&text, env, terminal.backend_mut());
                return Ok(Some(Event::Copied(notice)));
            }
            clipboard
                .expect("clipboard worker is running")
                .copy(text, env.clone());
            Ok(None)
        }
        Effect::PasteClipboard => Ok(crate::term::clipboard::read_text()
            .filter(|text| !text.is_empty())
            .map(Event::Paste)),
        _ => Ok(None),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Round {
    Open,
    Ticked,
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Handled {
    Done,
    Stepped,
}

trait Pump {
    fn now(&self) -> Instant;
    fn take(&mut self, queued: &mut VecDeque<Incoming>);
    fn handle(&mut self, incoming: Incoming) -> Handled;
    fn quit(&self) -> bool;
    fn frame_ready(&self, now: Instant) -> bool;
    fn tick(&mut self);
}

fn pump_round(pump: &mut impl Pump, queued: &mut VecDeque<Incoming>, due: Instant) -> Round {
    let started = pump.now();
    pump.take(queued);
    while !pump.quit() {
        let Some(incoming) = queued.pop_front() else {
            break;
        };
        if matches!(incoming, Incoming::InputClosed | Incoming::Ending) {
            return Round::Closed;
        }
        if pump.handle(incoming) == Handled::Stepped {
            pump.take(queued);
            continue;
        }
        let now = pump.now();
        if now.saturating_duration_since(started) >= FRAME_WINDOW || pump.frame_ready(now) {
            break;
        }
        if queued.is_empty() {
            pump.take(queued);
        }
    }
    if pump.quit() || pump.now() < due {
        return Round::Open;
    }
    pump.take(queued);
    if queued.iter().any(|q| matches!(q, Incoming::Term(..))) {
        return Round::Open;
    }
    pump.tick();
    Round::Ticked
}

struct LoopPump<'a, K: Kernel> {
    rx: &'a mpsc::Receiver<Incoming>,
    state: &'a mut UiState,
    kernel: &'a mut K,
    pending: &'a mut Pending,
    last_frame: Instant,
    focus_reported: bool,
    keys: Option<&'a mut Vec<String>>,
}

impl<K: Kernel> Pump for LoopPump<'_, K> {
    fn now(&self) -> Instant {
        Instant::now()
    }

    fn take(&mut self, queued: &mut VecDeque<Incoming>) {
        take_waiting(self.rx, queued);
    }

    fn handle(&mut self, incoming: Incoming) -> Handled {
        if let (Some(keys), Incoming::Term(crossterm::event::Event::Key(key), _)) =
            (self.keys.as_deref_mut(), &incoming)
            && key.kind == crossterm::event::KeyEventKind::Press
        {
            keys.push(key_mark(key));
        }
        let steps = self.kernel.debug_steps();
        let (event, at) = match incoming {
            Incoming::Term(ev, read_at) => {
                let event = translate(ev, self.focus_reported, crossterm::terminal::size);
                (event, Some(read_at))
            }
            Incoming::Kernel(msg) if !super::calls::for_current_session(&*self.kernel, &msg) => {
                (None, None)
            }
            Incoming::Kernel(msg) => (Some(Event::Kernel(msg)), None),
            Incoming::Clipboard(crate::term::clipboard::CopyUpdate::Output(bytes)) => {
                self.pending.clipboard_output.push(bytes);
                (None, None)
            }
            Incoming::Clipboard(crate::term::clipboard::CopyUpdate::Done(notice)) => {
                (Some(Event::Copied(notice)), None)
            }
            Incoming::Advance(due) => {
                advance_due(self.kernel, &due);
                if self.kernel.debug_steps() != steps {
                    self.pending.dirty = true;
                }
                (None, None)
            }
            Incoming::InputClosed | Incoming::Ending => (None, None),
        };
        if let Some(event) = event {
            let fx = dispatch(self.state, event, at.unwrap_or_else(Instant::now));
            apply_all(self.state, fx, self.kernel, self.pending);
        }
        if self.kernel.debug_steps() == steps {
            Handled::Done
        } else {
            Handled::Stepped
        }
    }

    fn quit(&self) -> bool {
        self.pending.quit
    }

    fn frame_ready(&self, now: Instant) -> bool {
        self.pending.dirty && now.saturating_duration_since(self.last_frame) >= FRAME_WINDOW
    }

    fn tick(&mut self) {
        let fx = dispatch(self.state, Event::Tick, Instant::now());
        apply_all(self.state, fx, self.kernel, self.pending);
    }
}

const TAKE_LIMIT: usize = 1024;
const JOIN_LIMIT: usize = 256 * 1024;

fn join_chunk(back: &mut KernelMsg, next: KernelMsg) -> Option<KernelMsg> {
    match (back, next) {
        (
            KernelMsg::Event(CoreEvent::TextChunk(text)),
            KernelMsg::Event(CoreEvent::TextChunk(more)),
        )
        | (
            KernelMsg::Event(CoreEvent::ThinkingChunk(text)),
            KernelMsg::Event(CoreEvent::ThinkingChunk(more)),
        ) if text.len() + more.len() <= JOIN_LIMIT => {
            text.push_str(&more);
            None
        }
        (_, next) => Some(next),
    }
}

fn take_waiting(rx: &mpsc::Receiver<Incoming>, queued: &mut VecDeque<Incoming>) {
    for _ in 0..TAKE_LIMIT {
        let Ok(msg) = rx.try_recv() else {
            return;
        };
        let msg = match (queued.back_mut(), msg) {
            (Some(Incoming::Kernel(back)), Incoming::Kernel(next)) => {
                match join_chunk(back, next) {
                    None => continue,
                    Some(next) => Incoming::Kernel(next),
                }
            }
            (_, msg) => msg,
        };
        queued.push_back(msg);
    }
}

#[derive(Debug, PartialEq, Eq)]
enum Beat {
    Send,
    Count,
    Stop,
}

struct Ticker {
    stopped: Arc<AtomicBool>,
}

struct Beats {
    due: Arc<AtomicUsize>,
    stopped: Arc<AtomicBool>,
}

impl Ticker {
    fn new() -> (Ticker, Beats) {
        let stopped = Arc::new(AtomicBool::new(false));
        let beats = Beats {
            due: Arc::new(AtomicUsize::new(0)),
            stopped: Arc::clone(&stopped),
        };
        (Ticker { stopped }, beats)
    }
}

impl Drop for Ticker {
    fn drop(&mut self) {
        self.stopped.store(true, Ordering::Release);
    }
}

impl Beats {
    fn count_beat(&self) -> bool {
        self.due.fetch_add(1, Ordering::AcqRel) > 0
    }

    fn decide(&self, already_out: bool) -> Beat {
        if self.stopped.load(Ordering::Acquire) {
            Beat::Stop
        } else if already_out {
            Beat::Count
        } else {
            Beat::Send
        }
    }

    fn advance(&self) -> Incoming {
        Incoming::Advance(Arc::clone(&self.due))
    }
}

fn spawn_ticker(tx: mpsc::Sender<Incoming>, interval: Duration) -> Ticker {
    let (ticker, beats) = Ticker::new();
    thread::spawn(move || {
        loop {
            thread::sleep(interval);
            let already_out = beats.count_beat();
            match beats.decide(already_out) {
                Beat::Stop => return,
                Beat::Count => {}
                Beat::Send => {
                    if tx.send(beats.advance()).is_err() {
                        return;
                    }
                }
            }
        }
    });
    ticker
}

fn advance_due<K: Kernel + ?Sized>(kernel: &mut K, due: &AtomicUsize) {
    for _ in 0..due.swap(0, Ordering::AcqRel) {
        if !kernel.debug_advance() {
            return;
        }
    }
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
        writeln!(out, "{}", super::lines::inert(line.trim_end()))?;
    }
    out.flush()
}

#[cfg(test)]
mod pump_tests {
    use super::ExitClock;
    use super::Patience;
    use super::mpsc;
    use std::collections::VecDeque;
    use std::time::Duration;
    use std::time::Instant;

    use crossterm::event::Event as Ce;
    use crossterm::event::KeyCode;
    use crossterm::event::KeyEvent;
    use crossterm::event::KeyModifiers;

    use super::FRAME_WINDOW;
    use super::Handled;
    use super::Incoming;
    use super::Pump;
    use super::Round;
    use super::pump_round;
    use crate::kernel::CoreEvent;
    use crate::kernel::KernelMsg;

    struct FakePump {
        clock: Instant,
        waiting: VecDeque<Incoming>,
        arrive_at_tick_check: Vec<Incoming>,
        cost: Duration,
        dirty_since: Option<Instant>,
        last_frame: Instant,
        quit_on: Option<String>,
        quit_on_tick: bool,
        quit: bool,
        steps_on: Option<(String, Vec<Incoming>)>,
        log: Vec<String>,
    }

    impl FakePump {
        fn new() -> Self {
            let start = Instant::now();
            Self {
                clock: start,
                waiting: VecDeque::new(),
                arrive_at_tick_check: Vec::new(),
                cost: Duration::from_millis(1),
                dirty_since: None,
                last_frame: start,
                quit_on: None,
                quit_on_tick: false,
                quit: false,
                steps_on: None,
                log: Vec::new(),
            }
        }
    }

    fn key(c: char) -> Incoming {
        Incoming::Term(
            Ce::Key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::NONE)),
            Instant::now(),
        )
    }

    fn chunk(text: &str) -> Incoming {
        Incoming::Kernel(KernelMsg::Event(CoreEvent::TextChunk(text.into())))
    }

    fn name(incoming: &Incoming) -> String {
        match incoming {
            Incoming::Term(Ce::Key(k), _) => match k.code {
                KeyCode::Char(c) => format!("key {c}"),
                _ => "key".into(),
            },
            Incoming::Kernel(KernelMsg::Event(CoreEvent::TextChunk(t))) => format!("chunk {t}"),
            _ => "other".into(),
        }
    }

    impl Pump for FakePump {
        fn now(&self) -> Instant {
            self.clock
        }

        fn take(&mut self, queued: &mut VecDeque<Incoming>) {
            queued.extend(self.waiting.drain(..));
        }

        fn handle(&mut self, incoming: Incoming) -> Handled {
            let name = name(&incoming);
            self.clock += self.cost;
            self.dirty_since.get_or_insert(self.clock);
            if self.quit_on.as_deref() == Some(name.as_str()) {
                self.quit = true;
            }
            self.log.push(name.clone());
            if self.waiting.is_empty() {
                self.waiting.extend(self.arrive_at_tick_check.drain(..));
            }
            match self.steps_on.take() {
                Some((on, sent)) if on == name => {
                    self.waiting.extend(sent);
                    Handled::Stepped
                }
                other => {
                    self.steps_on = other;
                    Handled::Done
                }
            }
        }

        fn quit(&self) -> bool {
            self.quit
        }

        fn frame_ready(&self, now: Instant) -> bool {
            self.dirty_since.is_some()
                && now.saturating_duration_since(self.last_frame) >= FRAME_WINDOW
        }

        fn tick(&mut self) {
            self.log.push("tick".into());
            if self.quit_on_tick {
                self.quit = true;
            }
        }
    }

    #[test]
    fn a_window_that_closes_during_the_exit_does_not_cut_the_saving_short() {
        let (tx, rx) = mpsc::channel();
        let moment = Duration::from_millis(1);
        let clock = ExitClock::fixed(Duration::from_secs(60));
        let mut patience = Patience::default();
        for closing in [Incoming::InputClosed, Incoming::Ending] {
            tx.send(closing).unwrap();
            assert!(!patience.ran_out(&rx, &clock, moment, false));
            assert!(!patience.ran_out(&rx, &clock, moment, true));
        }
        patience.closed_at = Instant::now().checked_sub(super::super::attach::CLOSED_WINDOW_WAIT);
        assert!(!patience.ran_out(&rx, &clock, moment, false));
        assert!(patience.ran_out(&rx, &clock, moment, true));

        let press = |c| {
            Incoming::Term(
                crossterm::event::Event::Key(crossterm::event::KeyEvent::new(
                    crossterm::event::KeyCode::Char(c),
                    crossterm::event::KeyModifiers::CONTROL,
                )),
                Instant::now(),
            )
        };
        let mut patience = Patience::default();
        tx.send(press('l')).unwrap();
        assert!(!patience.ran_out(&rx, &clock, moment, false));
        tx.send(press('c')).unwrap();
        assert!(patience.ran_out(&rx, &clock, moment, false));
    }

    #[test]
    fn what_the_kernel_says_during_the_exit_is_progress_and_a_forced_exit_waits_for_nothing() {
        let (tx, rx) = mpsc::channel();
        let moment = Duration::from_millis(1);
        let clock = ExitClock::new(Duration::from_millis(200), Duration::from_secs(30));
        let first = clock.deadline();
        std::thread::sleep(Duration::from_millis(50));
        let mut patience = Patience::default();
        tx.send(Incoming::Kernel(KernelMsg::Warning("noted".into())))
            .unwrap();
        assert!(!patience.ran_out(&rx, &clock, moment, false));
        assert_eq!(clock.deadline(), first);
        for said in [
            KernelMsg::Event(CoreEvent::TextChunk("x".into())),
            KernelMsg::RunEnded(crate::kernel::RunEnd::new(
                crate::kernel::RunOutcome::Aborted,
                None,
            )),
        ] {
            let before = clock.deadline();
            std::thread::sleep(Duration::from_millis(20));
            tx.send(Incoming::Kernel(said)).unwrap();
            assert!(!patience.ran_out(&rx, &clock, moment, false));
            assert!(clock.deadline() > before);
        }

        let mut forced = Patience {
            forced: true,
            ..Patience::default()
        };
        let asked = Instant::now();
        assert!(forced.ran_out(&rx, &clock, Duration::from_secs(5), false));
        assert!(asked.elapsed() < Duration::from_secs(1));
    }

    #[test]
    fn a_due_tick_runs_after_the_keys_already_queued() {
        let mut pump = FakePump::new();
        let due = pump.clock;
        let mut queued = VecDeque::from([key('a'), key('b')]);
        assert_eq!(pump_round(&mut pump, &mut queued, due), Round::Ticked);
        assert_eq!(pump.log, ["key a", "key b", "tick"]);
    }

    #[test]
    fn a_frame_break_leaves_the_queued_key_ahead_of_the_due_tick() {
        let mut pump = FakePump::new();
        pump.cost = FRAME_WINDOW + Duration::from_millis(4);
        let due = pump.clock;
        let mut queued = VecDeque::from([chunk("slow"), key('a')]);
        assert_eq!(pump_round(&mut pump, &mut queued, due), Round::Open);
        assert_eq!(pump.log, ["chunk slow"]);
        assert_eq!(queued.len(), 1);
        pump.last_frame = pump.clock;
        pump.dirty_since = None;
        pump.cost = Duration::from_millis(1);
        assert_eq!(pump_round(&mut pump, &mut queued, due), Round::Ticked);
        assert_eq!(pump.log, ["chunk slow", "key a", "tick"]);
    }

    #[test]
    fn a_key_that_arrives_while_the_round_drains_goes_before_the_tick() {
        let mut pump = FakePump::new();
        pump.arrive_at_tick_check.push(key('z'));
        let due = pump.clock;
        let mut queued = VecDeque::from([chunk("one")]);
        let round = pump_round(&mut pump, &mut queued, due);
        assert_eq!(pump.log, ["chunk one", "key z", "tick"], "{round:?}");
    }

    #[test]
    fn a_key_taken_at_the_tick_check_holds_the_tick_back() {
        struct Late(FakePump);
        impl Pump for Late {
            fn now(&self) -> Instant {
                self.0.now()
            }
            fn take(&mut self, queued: &mut VecDeque<Incoming>) {
                self.0.take(queued);
                if self.0.log.len() == 1 && queued.is_empty() {
                    queued.push_back(key('l'));
                }
            }
            fn handle(&mut self, incoming: Incoming) -> Handled {
                self.0.handle(incoming)
            }
            fn quit(&self) -> bool {
                self.0.quit()
            }
            fn frame_ready(&self, now: Instant) -> bool {
                self.0.frame_ready(now)
            }
            fn tick(&mut self) {
                self.0.tick();
            }
        }
        let mut pump = Late(FakePump::new());
        pump.0.cost = FRAME_WINDOW + Duration::from_millis(4);
        let due = pump.0.clock;
        let mut queued = VecDeque::from([chunk("slow")]);
        assert_eq!(pump_round(&mut pump, &mut queued, due), Round::Open);
        assert_eq!(pump.0.log, ["chunk slow"]);
        assert!(matches!(queued.front(), Some(Incoming::Term(..))));
    }

    #[test]
    fn a_kernel_step_is_drawn_together_with_what_it_sent() {
        let mut pump = FakePump::new();
        pump.clock += FRAME_WINDOW;
        pump.steps_on = Some(("key s".into(), vec![chunk("stepped")]));
        let due = pump.clock + Duration::from_secs(1);
        let mut queued = VecDeque::from([key('s')]);
        assert_eq!(pump_round(&mut pump, &mut queued, due), Round::Open);
        assert_eq!(pump.log, ["key s", "chunk stepped"]);
        assert!(queued.is_empty());
    }

    #[test]
    fn a_chunk_that_arrives_without_a_step_is_handled_before_the_frame_it_makes_due() {
        let mut pump = FakePump::new();
        pump.clock += FRAME_WINDOW;
        let due = pump.clock + Duration::from_secs(1);
        let mut queued = VecDeque::from([chunk("last")]);
        assert_eq!(pump_round(&mut pump, &mut queued, due), Round::Open);
        assert_eq!(pump.log, ["chunk last"]);
        assert!(queued.is_empty());
        assert!(pump.frame_ready(pump.now()));
    }

    #[test]
    fn a_quit_from_a_key_stops_the_round_and_the_tick() {
        let mut pump = FakePump::new();
        pump.quit_on = Some("key q".into());
        let due = pump.clock;
        let mut queued = VecDeque::from([key('q'), chunk("after")]);
        assert_eq!(pump_round(&mut pump, &mut queued, due), Round::Open);
        assert_eq!(pump.log, ["key q"]);
    }

    #[test]
    fn a_quit_from_the_tick_stops_the_next_round() {
        let mut pump = FakePump::new();
        pump.quit_on_tick = true;
        let due = pump.clock;
        let mut queued = VecDeque::new();
        assert_eq!(pump_round(&mut pump, &mut queued, due), Round::Ticked);
        queued.push_back(key('x'));
        assert_eq!(pump_round(&mut pump, &mut queued, due), Round::Open);
        assert_eq!(pump.log, ["tick"]);
    }

    #[test]
    fn a_tick_that_is_not_due_does_not_run() {
        let mut pump = FakePump::new();
        let due = pump.clock + Duration::from_secs(1);
        let mut queued = VecDeque::from([key('a')]);
        assert_eq!(pump_round(&mut pump, &mut queued, due), Round::Open);
        assert_eq!(pump.log, ["key a"]);
    }

    #[test]
    fn closing_input_ends_the_round_without_a_tick() {
        let mut pump = FakePump::new();
        let due = pump.clock;
        let mut queued = VecDeque::from([key('a'), Incoming::InputClosed, key('b')]);
        assert_eq!(pump_round(&mut pump, &mut queued, due), Round::Closed);
        assert_eq!(pump.log, ["key a"]);
    }
}

#[cfg(test)]
mod ticker_tests {
    use std::collections::VecDeque;
    use std::sync::Arc;
    use std::sync::atomic::AtomicUsize;
    use std::sync::mpsc;
    use std::time::Duration;
    use std::time::Instant;

    use super::Beat;
    use super::Incoming;
    use super::Ticker;
    use super::advance_due;
    use super::spawn_ticker;
    use super::take_waiting;
    use crate::kernel::CoreEvent;
    use crate::kernel::Kernel;
    use crate::kernel::KernelMsg;
    use crate::kernel::KernelSink;
    use crate::kernel::fake::FakeKernel;
    use crate::kernel::fake::Pace;
    use crate::kernel::fake::Script;

    #[test]
    fn a_ticker_whose_advance_is_not_taken_queues_no_second_one() {
        let (tx, rx) = mpsc::channel();
        let _ticker = spawn_ticker(tx, Duration::from_millis(1));
        std::thread::sleep(Duration::from_millis(80));
        let waiting = rx
            .try_iter()
            .filter(|m| matches!(m, Incoming::Advance { .. }))
            .count();
        assert_eq!(waiting, 1);
    }

    #[test]
    fn the_waiting_advance_carries_every_tick_it_missed() {
        let (tx, rx) = mpsc::channel();
        let _ticker = spawn_ticker(tx, Duration::from_millis(1));
        let Ok(Incoming::Advance(due)) = rx.recv_timeout(Duration::from_secs(5)) else {
            panic!("no advance");
        };
        let gone = Instant::now() + Duration::from_secs(5);
        while due.load(std::sync::atomic::Ordering::Acquire) < 20 && Instant::now() < gone {
            std::thread::sleep(Duration::from_millis(1));
        }
        assert!(due.load(std::sync::atomic::Ordering::Acquire) >= 20);
        assert!(rx.try_recv().is_err());
    }

    #[test]
    fn the_missed_steps_run_together_and_their_chunks_join() {
        let (tx, rx) = mpsc::channel::<Incoming>();
        let sink: KernelSink = Arc::new(move |msg| {
            let _ = tx.send(Incoming::Kernel(msg));
        });
        let script = Script::parse("think one\nthink two\nthink three\nthink four\n").unwrap();
        let mut kernel = FakeKernel::new(script, Pace::Manual, sink);
        while rx.try_recv().is_ok() {}
        advance_due(&mut kernel, &AtomicUsize::new(3));
        assert_eq!(kernel.debug_steps(), 3);
        let mut queued = VecDeque::new();
        take_waiting(&rx, &mut queued);
        let thinking: Vec<&str> = queued
            .iter()
            .filter_map(|q| match q {
                Incoming::Kernel(KernelMsg::Event(CoreEvent::ThinkingChunk(text))) => {
                    Some(text.as_str())
                }
                _ => None,
            })
            .collect();
        assert_eq!(thinking, ["onetwothree"]);
    }

    #[test]
    fn a_beat_whose_advance_is_handled_between_count_and_decision_keeps_ticking() {
        let (tx, _rx) = mpsc::channel::<Incoming>();
        let sink: KernelSink = Arc::new(move |msg| {
            let _ = tx.send(Incoming::Kernel(msg));
        });
        let script = Script::parse("think one\nthink two\nthink three\n").unwrap();
        let mut kernel = FakeKernel::new(script, Pace::Manual, sink);
        let (_ticker, beats) = Ticker::new();

        let already_out = beats.count_beat();
        assert_eq!(beats.decide(already_out), Beat::Send);
        let Incoming::Advance(sent) = beats.advance() else {
            unreachable!()
        };

        let already_out = beats.count_beat();
        advance_due(&mut kernel, &sent);
        drop(sent);
        assert_eq!(beats.decide(already_out), Beat::Count);
        assert_eq!(kernel.debug_steps(), 2);

        let already_out = beats.count_beat();
        assert_eq!(beats.decide(already_out), Beat::Send);
    }

    #[test]
    fn a_beat_after_the_handle_is_dropped_stops_the_ticker() {
        let (ticker, beats) = Ticker::new();
        drop(ticker);
        let already_out = beats.count_beat();
        assert_eq!(beats.decide(already_out), Beat::Stop);
    }

    #[test]
    fn the_ticker_thread_ends_once_its_handle_is_dropped() {
        let (tx, rx) = mpsc::channel();
        let ticker = spawn_ticker(tx, Duration::from_millis(1));
        let first = rx.recv_timeout(Duration::from_secs(5));
        assert!(matches!(first, Ok(Incoming::Advance(_))));
        drop(ticker);
        let gone = Instant::now() + Duration::from_secs(5);
        let ended = loop {
            match rx.recv_timeout(gone.saturating_duration_since(Instant::now())) {
                Ok(_) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => break true,
                Err(mpsc::RecvTimeoutError::Timeout) => break false,
            }
        };
        assert!(ended);
    }

    #[test]
    fn advance_marks_dirty_only_when_a_step_runs() {
        let (tx, rx) = mpsc::channel::<Incoming>();
        let sink: KernelSink = Arc::new(move |msg| {
            let _ = tx.send(Incoming::Kernel(msg));
        });
        let script = Script::parse("think one\n").unwrap();
        let mut kernel = FakeKernel::new(script, Pace::Manual, sink);
        let mut state = super::UiState::new(kernel.session_info(), 80, 24);
        let mut pending = super::Pending::default();
        {
            let mut pump = super::LoopPump {
                rx: &rx,
                state: &mut state,
                kernel: &mut kernel,
                pending: &mut pending,
                last_frame: Instant::now(),
                focus_reported: false,
                keys: None,
            };
            let due = Arc::new(AtomicUsize::new(1));
            assert_eq!(
                super::Pump::handle(&mut pump, Incoming::Advance(due)),
                super::Handled::Stepped
            );
        }
        assert!(pending.dirty);
        assert_eq!(kernel.debug_steps(), 1);

        pending.dirty = false;
        {
            let mut pump = super::LoopPump {
                rx: &rx,
                state: &mut state,
                kernel: &mut kernel,
                pending: &mut pending,
                last_frame: Instant::now(),
                focus_reported: false,
                keys: None,
            };
            let due = Arc::new(AtomicUsize::new(1));
            assert_eq!(
                super::Pump::handle(&mut pump, Incoming::Advance(due)),
                super::Handled::Done
            );
        }
        assert!(!pending.dirty);
        assert_eq!(kernel.debug_steps(), 1);
    }

    #[test]
    fn clipboard_worker_output_and_notice_reach_the_ui_loop() {
        use crate::term::clipboard::CopyNotice;
        use crate::term::clipboard::CopyUpdate;
        use std::num::NonZeroUsize;

        let (tx, rx) = mpsc::channel::<Incoming>();
        let sink: KernelSink = Arc::new(move |msg| {
            let _ = tx.send(Incoming::Kernel(msg));
        });
        let mut kernel = FakeKernel::new(Script::parse("").unwrap(), Pace::Manual, sink);
        let mut state = super::UiState::new(kernel.session_info(), 80, 24);
        let mut pending = super::Pending::default();
        let notice = Some(CopyNotice::SystemClipboard {
            chars: NonZeroUsize::new(2).unwrap(),
        });
        let mut pump = super::LoopPump {
            rx: &rx,
            state: &mut state,
            kernel: &mut kernel,
            pending: &mut pending,
            last_frame: Instant::now(),
            focus_reported: false,
            keys: None,
        };
        assert_eq!(
            super::Pump::handle(
                &mut pump,
                Incoming::Clipboard(CopyUpdate::Output(b"osc52".to_vec()))
            ),
            super::Handled::Done
        );
        assert_eq!(pump.pending.clipboard_output, vec![b"osc52".to_vec()]);
        assert_eq!(
            super::Pump::handle(&mut pump, Incoming::Clipboard(CopyUpdate::Done(notice))),
            super::Handled::Done
        );
        assert_eq!(pump.state.copied, notice);
        assert!(pump.pending.dirty);
    }

    #[test]
    fn a_focus_event_counts_only_when_the_terminal_was_asked_for_it() {
        use crossterm::event::Event as Terminal;
        let (tx, rx) = mpsc::channel::<Incoming>();
        let sink: KernelSink = Arc::new(move |msg| {
            let _ = tx.send(Incoming::Kernel(msg));
        });
        let mut kernel = FakeKernel::new(Script::parse("").unwrap(), Pace::Manual, sink);
        for asked in [false, true] {
            let mut state = super::UiState::new(kernel.session_info(), 80, 24);
            let mut pending = super::Pending::default();
            let mut pump = super::LoopPump {
                rx: &rx,
                state: &mut state,
                kernel: &mut kernel,
                pending: &mut pending,
                last_frame: Instant::now(),
                focus_reported: asked,
                keys: None,
            };
            super::Pump::handle(
                &mut pump,
                Incoming::Term(Terminal::FocusLost, Instant::now()),
            );
            assert_eq!(state.share.focused, !asked);
        }
    }

    #[test]
    fn persist_history_retries_once_per_generation_and_forces_on_exit() {
        let dir =
            std::env::temp_dir().join(format!("metacodes-history-sync-{}", std::process::id()));
        let path = dir.join("history");
        let mut sync = super::HistorySync::new(0, &[]);
        let attempts = std::cell::Cell::new(0usize);
        let mut saved: Vec<String> = Vec::new();
        let mut record_call = |fail: bool, pending: &[String]| -> std::io::Result<()> {
            attempts.set(attempts.get() + 1);
            if fail {
                Err(std::io::Error::from(std::io::ErrorKind::WouldBlock))
            } else {
                saved.extend(pending.iter().cloned());
                Ok(())
            }
        };

        let first = vec!["one".to_string()];
        for _ in 0..3 {
            super::persist_history_with(Some(&path), 1, &first, &mut sync, false, |_, pending| {
                record_call(true, pending)
            });
        }
        assert_eq!(attempts.get(), 1);
        assert!(!sync.disabled);
        assert_eq!(sync.saved_gen, 0);

        let second = vec!["one".to_string(), "two".to_string()];
        super::persist_history_with(Some(&path), 2, &second, &mut sync, false, |_, pending| {
            record_call(true, pending)
        });
        assert_eq!(attempts.get(), 2);
        assert_eq!(sync.saved_gen, 0);

        super::persist_history_with(Some(&path), 2, &second, &mut sync, true, |_, pending| {
            record_call(false, pending)
        });
        assert_eq!(attempts.get(), 3);
        assert_eq!(sync.saved_gen, 2);
        assert_eq!(saved, vec!["one".to_string(), "two".to_string()]);
    }
}
