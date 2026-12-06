pub mod dialog;
pub mod run;

use std::collections::HashMap;
use std::time::Duration;
use std::time::Instant;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;

use crate::commands;
use crate::composer::Composer;
use crate::composer::ComposerAction;
use crate::kernel::CoreEvent;
use crate::kernel::KernelMsg;
use crate::kernel::RunEnd;
use crate::kernel::RunOutcome;
use crate::kernel::ScriptAction;
use crate::kernel::SessionInfo;
use crate::kernel::UiResponse;
use crate::kernel::event::Disposition;
use crate::kernel::event::Usage;
use crate::transcript::Cell;
use crate::transcript::CellKind;
use crate::transcript::Transcript;
use crate::view;
use dialog::Dialog;
use dialog::DialogOutcome;

pub const DOUBLE_PRESS: Duration = Duration::from_millis(800);
pub const HISTORY_MAX: usize = 1000;

pub const VERBS: [&str; 50] = [
    "Thinking",
    "Pondering",
    "Cooking",
    "Brewing",
    "Conjuring",
    "Noodling",
    "Computing",
    "Crunching",
    "Churning",
    "Tinkering",
    "Wrangling",
    "Sculpting",
    "Assembling",
    "Orchestrating",
    "Synthesizing",
    "Untangling",
    "Percolating",
    "Marinating",
    "Distilling",
    "Reticulating",
    "Calibrating",
    "Forging",
    "Weaving",
    "Spinning",
    "Hatching",
    "Plotting",
    "Scheming",
    "Divining",
    "Channeling",
    "Summoning",
    "Crafting",
    "Polishing",
    "Tuning",
    "Wiring",
    "Stitching",
    "Composing",
    "Drafting",
    "Mulling",
    "Ruminating",
    "Cogitating",
    "Processing",
    "Calculating",
    "Iterating",
    "Pondering",
    "Deliberating",
    "Whirring",
    "Buzzing",
    "Humming",
    "Simmering",
    "Bubbling",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PressKind {
    ExitCtrlC,
    ExitCtrlD,
    ClearInput,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Press {
    pub kind: PressKind,
    pub at: Instant,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Thinking {
    pub text: String,
    pub started: Instant,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Generating {
    pub started: Instant,
    pub verb: &'static str,
    pub thinking: Option<Thinking>,
    pub current_tool: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Phase {
    Input,
    Generating(Generating),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    Key(KeyEvent),
    Paste(String),
    Resize(u16, u16),
    Tick,
    Kernel(KernelMsg),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Effect {
    Redraw,
    ClearAndRedraw,
    Quit,
    RunInput(String),
    Abort,
    Answer(UiResponse),
    NewSession,
    KernelAdvance,
    WriteStderr(String),
    Panic,
}

pub struct UiState {
    pub transcript: Transcript,
    pub composer: Composer,
    pub history: Vec<String>,
    pub history_pos: Option<usize>,
    pub history_stash: String,
    pub width: u16,
    pub height: u16,
    pub phase: Phase,
    pub dialog: Option<Dialog>,
    pub press: Option<Press>,
    pub usage: Usage,
    pub cost_usd: f64,
    pub info: SessionInfo,
    pub clock: Instant,
    pub verb_seed: u64,
    pub queued: Vec<String>,
    pub debug_keys: bool,
    pub shift_newline: bool,
    pub segment_cell: Option<usize>,
    pub tool_cells: HashMap<String, usize>,
}

impl UiState {
    pub fn new(info: SessionInfo, width: u16, height: u16) -> Self {
        let mut state = Self {
            transcript: Transcript::new(),
            composer: Composer::new(),
            history: Vec::new(),
            history_pos: None,
            history_stash: String::new(),
            width,
            height,
            phase: Phase::Input,
            dialog: None,
            press: None,
            usage: Usage::default(),
            cost_usd: 0.0,
            info,
            clock: Instant::now(),
            verb_seed: 0,
            queued: Vec::new(),
            debug_keys: false,
            shift_newline: false,
            segment_cell: None,
            tool_cells: HashMap::new(),
        };
        state.push_banner();
        state
    }

    pub fn push_banner(&mut self) {
        let title = format!(" metacodes v{} ", self.info.version);
        let lines = vec![self.info.model_line.clone(), self.info.cwd.clone()];
        self.transcript.push_cell(Cell::banner(&title, &lines));
    }

    pub fn transcript_height(&self) -> u16 {
        view::layout(self).transcript.height
    }

    pub fn is_generating(&self) -> bool {
        matches!(self.phase, Phase::Generating(_))
    }

    pub fn press_active(&self, kind: PressKind) -> bool {
        matches!(self.press, Some(p) if p.kind == kind && self.clock.duration_since(p.at) < DOUBLE_PRESS)
    }

    pub fn exit_hint(&self) -> Option<&'static str> {
        match self.press {
            Some(p) if self.press_active(p.kind) => match p.kind {
                PressKind::ExitCtrlC => Some("Press Ctrl-C again to exit"),
                PressKind::ExitCtrlD => Some("Press Ctrl-D again to exit"),
                PressKind::ClearInput => None,
            },
            _ => None,
        }
    }

    pub fn above_box_notice(&self) -> Option<&'static str> {
        if self.press_active(PressKind::ClearInput) {
            Some("Esc again to clear")
        } else {
            None
        }
    }

    fn arm(&mut self, kind: PressKind) -> bool {
        if self.press_active(kind) {
            self.press = None;
            return true;
        }
        self.press = Some(Press {
            kind,
            at: self.clock,
        });
        false
    }

    fn start_generating(&mut self) {
        let verb = VERBS[(self.verb_seed % VERBS.len() as u64) as usize];
        self.verb_seed = self.verb_seed.wrapping_add(1);
        self.phase = Phase::Generating(Generating {
            started: self.clock,
            verb,
            thinking: None,
            current_tool: None,
        });
    }

    fn generating_mut(&mut self) -> Option<&mut Generating> {
        match &mut self.phase {
            Phase::Generating(g) => Some(g),
            Phase::Input => None,
        }
    }

    pub fn push_history(&mut self, text: &str) {
        if text.trim().is_empty() {
            return;
        }
        if self.history.last().map(String::as_str) != Some(text) {
            self.history.push(text.to_string());
            if self.history.len() > HISTORY_MAX {
                self.history.remove(0);
            }
        }
        self.history_pos = None;
    }

    fn collapse_thinking(&mut self) {
        let clock = self.clock;
        let Some(thinking) = self.generating_mut().and_then(|g| g.thinking.take()) else {
            return;
        };
        let ms = clock.duration_since(thinking.started).as_millis() as u64;
        let secs = ((ms + 500) / 1000).max(1);
        self.transcript
            .push(CellKind::Thinking, &format!("✻ Thought for {secs}s"));
    }

    pub fn echo_user(&mut self, text: &str) {
        self.transcript.push(CellKind::User, text);
        self.transcript.scroll_to_bottom();
    }

    pub fn push_result(&mut self, text: &str) {
        self.transcript.push(CellKind::CommandResult, text);
    }
}

pub fn dispatch(state: &mut UiState, event: Event, now: Instant) -> Vec<Effect> {
    state.clock = now;
    match event {
        Event::Key(key) => dispatch_key(state, key, now),
        Event::Paste(text) => {
            state.press = None;
            if let Some(dialog) = &mut state.dialog {
                dialog.paste(&text);
            } else {
                state.composer.handle_paste(text);
            }
            vec![Effect::Redraw]
        }
        Event::Resize(width, height) => {
            state.width = width;
            state.height = height;
            vec![Effect::Redraw]
        }
        Event::Tick => {
            let mut fx = Vec::new();
            if state.composer.flush_paste_burst_if_due(now) {
                fx.push(Effect::Redraw);
            }
            if let Some(p) = state.press
                && !state.press_active(p.kind)
            {
                state.press = None;
                fx.push(Effect::Redraw);
            }
            if state.is_generating() {
                fx.push(Effect::Redraw);
            }
            fx
        }
        Event::Kernel(msg) => dispatch_kernel(state, msg),
    }
}

fn dispatch_kernel(state: &mut UiState, msg: KernelMsg) -> Vec<Effect> {
    match msg {
        KernelMsg::Event(event) => dispatch_core_event(state, event),
        KernelMsg::UiRequest(request) => {
            state.collapse_thinking();
            state.dialog = Some(Dialog::new(request));
            vec![Effect::Redraw]
        }
        KernelMsg::RunEnded(end) => run_ended(state, end),
        KernelMsg::Script(action) => match action {
            ScriptAction::Submit(text) => submit(state, text),
            ScriptAction::Notice(text) => {
                state.transcript.push(CellKind::Notice, &text);
                vec![Effect::Redraw]
            }
            ScriptAction::Stderr(text) => vec![Effect::WriteStderr(text), Effect::Redraw],
            ScriptAction::Panic => vec![Effect::Panic],
        },
    }
}

fn dispatch_core_event(state: &mut UiState, event: CoreEvent) -> Vec<Effect> {
    match event {
        CoreEvent::TextChunk(text) => {
            state.collapse_thinking();
            let idx = match state.segment_cell {
                Some(idx) => idx,
                None => {
                    let idx = state.transcript.push(CellKind::Assistant, "");
                    state.segment_cell = Some(idx);
                    idx
                }
            };
            state.transcript.append_to(idx, &text);
        }
        CoreEvent::OutputSegmentBegin(_) => state.segment_cell = None,
        CoreEvent::OutputSegmentEnd(end) => {
            if end.disposition == Disposition::Discarded
                && let Some(idx) = state.segment_cell
            {
                state.transcript.update(idx, |cell| cell.text.clear());
            }
            state.segment_cell = None;
        }
        CoreEvent::ThinkingChunk(text) => {
            let clock = state.clock;
            if let Some(g) = state.generating_mut() {
                g.thinking
                    .get_or_insert_with(|| crate::app::Thinking {
                        text: String::new(),
                        started: clock,
                    })
                    .text
                    .push_str(&text);
            }
        }
        CoreEvent::ThinkingDiscarded(discarded) => {
            if let Some(thinking) = state.generating_mut().and_then(|g| g.thinking.as_mut()) {
                let keep = thinking.text.len().saturating_sub(discarded.bytes as usize);
                let mut cut = keep;
                while !thinking.text.is_char_boundary(cut) {
                    cut -= 1;
                }
                thinking.text.truncate(cut);
            }
        }
        CoreEvent::ToolStart(start) => {
            state.collapse_thinking();
            state.segment_cell = None;
            let idx = state
                .transcript
                .push_cell(Cell::tool(&start.id, &start.name, &start.input));
            state.tool_cells.insert(start.id.clone(), idx);
            if let Some(g) = state.generating_mut() {
                g.current_tool = Some(start.name);
            }
        }
        CoreEvent::ToolResult(result) => {
            let idx = match state.tool_cells.get(&result.id) {
                Some(&idx) => idx,
                None => {
                    state
                        .transcript
                        .push_cell(Cell::tool(&result.id, &result.name, &result.input))
                }
            };
            state.transcript.update(idx, |cell| {
                if let Some(tool) = &mut cell.tool {
                    tool.result = Some((result.content.clone(), result.is_error));
                }
            });
            if let Some(g) = state.generating_mut() {
                g.current_tool = None;
            }
        }
        CoreEvent::Usage(usage) => state.usage.add(&usage),
        CoreEvent::ModelError(error) => {
            state.transcript.push(CellKind::Error, &error.message);
        }
        CoreEvent::ToolProgress(_)
        | CoreEvent::RetryNotice(_)
        | CoreEvent::RunState(_)
        | CoreEvent::StreamDone
        | CoreEvent::Other(_) => return Vec::new(),
    }
    vec![Effect::Redraw]
}

fn run_ended(state: &mut UiState, end: RunEnd) -> Vec<Effect> {
    state.collapse_thinking();
    state.segment_cell = None;
    state.dialog = None;
    if end.outcome == RunOutcome::Failed {
        let name = end.error.unwrap_or_else(|| "RunFailed".to_string());
        state
            .transcript
            .push(CellKind::Error, &format!("Error: {name}"));
    }
    state.phase = Phase::Input;
    let mut fx = vec![Effect::Redraw];
    if !state.queued.is_empty() {
        let next = state.queued.remove(0);
        fx.extend(submit(state, next));
    }
    fx
}

pub fn submit(state: &mut UiState, text: String) -> Vec<Effect> {
    if state.is_generating() {
        state.queued.push(text);
        return vec![Effect::Redraw];
    }
    state.push_history(&text);
    if let Some(fx) = commands::dispatch(state, &text) {
        return fx;
    }
    state.echo_user(&text);
    state.start_generating();
    vec![Effect::RunInput(text), Effect::Redraw]
}

fn dispatch_key(state: &mut UiState, key: KeyEvent, now: Instant) -> Vec<Effect> {
    if key.kind == KeyEventKind::Release {
        return Vec::new();
    }
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    if state.debug_keys {
        match key.code {
            KeyCode::F(12) => return vec![Effect::KernelAdvance, Effect::Redraw],
            KeyCode::F(9) => {
                return vec![Effect::WriteStderr(
                    "stderr: a stray line written by another thread".to_string(),
                )];
            }
            _ => {}
        }
    }
    if let Some(dialog) = &mut state.dialog {
        if ctrl && key.code == KeyCode::Char('c') {
            let answer = dialog.cancel_response();
            state.dialog = None;
            return vec![Effect::Answer(answer), Effect::Abort, Effect::Redraw];
        }
        if ctrl && key.code == KeyCode::Char('l') {
            return vec![Effect::ClearAndRedraw];
        }
        return match dialog.handle_key(key) {
            DialogOutcome::Pending => vec![Effect::Redraw],
            DialogOutcome::Done(answer) => {
                state.dialog = None;
                vec![Effect::Answer(answer), Effect::Redraw]
            }
        };
    }
    let width = state.width;
    let body = state.transcript_height();
    match key.code {
        KeyCode::Char('l') if ctrl => return vec![Effect::ClearAndRedraw],
        KeyCode::PageUp => {
            state.transcript.page_up(width, body);
            return vec![Effect::Redraw];
        }
        KeyCode::PageDown => {
            state.transcript.page_down(width, body);
            return vec![Effect::Redraw];
        }
        KeyCode::End if ctrl => {
            state.transcript.scroll_to_bottom();
            return vec![Effect::Redraw];
        }
        _ => {}
    }
    let pressed = state.press.map(|p| p.kind);
    match key.code {
        KeyCode::Char('c') if ctrl => {
            if state.is_generating() {
                state.composer.set_text("");
                state.press = None;
                return vec![Effect::Abort, Effect::Redraw];
            }
            if state.arm(PressKind::ExitCtrlC) {
                return vec![Effect::Quit];
            }
            state.composer.set_text("");
            return vec![Effect::Redraw];
        }
        KeyCode::Char('d') if ctrl && state.composer.is_empty() && !state.is_generating() => {
            if state.arm(PressKind::ExitCtrlD) {
                return vec![Effect::Quit];
            }
            return vec![Effect::Redraw];
        }
        KeyCode::Esc => {
            if state.is_generating() {
                state.press = None;
                return vec![Effect::Abort, Effect::Redraw];
            }
            if state.composer.is_empty() {
                return Vec::new();
            }
            if state.arm(PressKind::ClearInput) {
                let draft = state.composer.text().to_string();
                state.push_history(&draft);
                state.composer.set_text("");
            }
            return vec![Effect::Redraw];
        }
        _ => {}
    }
    if pressed.is_some() {
        state.press = None;
    }
    if !ctrl && let Some(fx) = history_key(state, key) {
        return fx;
    }
    match state.composer.handle_key(key, now) {
        ComposerAction::Submitted(text) => {
            state.history_pos = None;
            submit(state, text)
        }
        ComposerAction::None => vec![Effect::Redraw],
    }
}

fn history_key(state: &mut UiState, key: KeyEvent) -> Option<Vec<Effect>> {
    let text = state.composer.text();
    let cursor = state.composer.cursor();
    match key.code {
        KeyCode::Up if !text[..cursor].contains('\n') && !state.history.is_empty() => {
            let pos = match state.history_pos {
                None => {
                    state.history_stash = text.to_string();
                    state.history.len() - 1
                }
                Some(0) => 0,
                Some(p) => p - 1,
            };
            state.history_pos = Some(pos);
            let entry = state.history[pos].clone();
            state.composer.set_text(&entry);
            Some(vec![Effect::Redraw])
        }
        KeyCode::Down if !text[cursor..].contains('\n') && state.history_pos.is_some() => {
            let pos = state.history_pos.unwrap_or(0) + 1;
            if pos >= state.history.len() {
                state.history_pos = None;
                let stash = std::mem::take(&mut state.history_stash);
                state.composer.set_text(&stash);
            } else {
                state.history_pos = Some(pos);
                let entry = state.history[pos].clone();
                state.composer.set_text(&entry);
            }
            Some(vec![Effect::Redraw])
        }
        _ => None,
    }
}
