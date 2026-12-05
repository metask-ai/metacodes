use std::time::Instant;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;

use crate::composer::Composer;
use crate::composer::ComposerAction;
use crate::demo::Script;
use crate::demo::Step;
use crate::transcript::CellKind;
use crate::transcript::Transcript;
use crate::view;

pub struct UiState {
    pub transcript: Transcript,
    pub composer: Composer,
    pub script: Script,
    pub width: u16,
    pub height: u16,
    pub steps_run: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    Key(KeyEvent),
    Paste(String),
    Resize(u16, u16),
    Advance,
    Tick,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Effect {
    Redraw,
    ClearAndRedraw,
    WriteStderr(String),
    Panic,
    Quit,
}

impl UiState {
    pub fn new(script: Script, width: u16, height: u16) -> Self {
        Self {
            transcript: Transcript::new(),
            composer: Composer::new(),
            script,
            width,
            height,
            steps_run: 0,
        }
    }

    pub fn transcript_height(&self) -> u16 {
        view::layout(self).transcript.height
    }
}

pub fn dispatch(state: &mut UiState, event: Event, now: Instant) -> Vec<Effect> {
    match event {
        Event::Key(key) => dispatch_key(state, key, now),
        Event::Paste(text) => {
            state.composer.handle_paste(text);
            vec![Effect::Redraw]
        }
        Event::Resize(width, height) => {
            state.width = width;
            state.height = height;
            vec![Effect::Redraw]
        }
        Event::Advance => run_step(state),
        Event::Tick => {
            if state.composer.flush_paste_burst_if_due(now) {
                vec![Effect::Redraw]
            } else {
                Vec::new()
            }
        }
    }
}

fn run_step(state: &mut UiState) -> Vec<Effect> {
    let Some(step) = state.script.advance() else {
        return Vec::new();
    };
    state.steps_run += 1;
    match step {
        Step::Push(kind, text) => state.transcript.push(kind, &text),
        Step::Stream(text) => state.transcript.append_to_last(&text),
        Step::Stderr(text) => return vec![Effect::WriteStderr(text), Effect::Redraw],
        Step::Panic => return vec![Effect::Panic],
    }
    vec![Effect::Redraw]
}

fn dispatch_key(state: &mut UiState, key: KeyEvent, now: Instant) -> Vec<Effect> {
    if key.kind == KeyEventKind::Release {
        return Vec::new();
    }
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    let width = state.width;
    let body = state.transcript_height();
    match key.code {
        KeyCode::Char('c') if ctrl => {
            if state.composer.is_empty() {
                vec![Effect::Quit]
            } else {
                state.composer.set_text("");
                vec![Effect::Redraw]
            }
        }
        KeyCode::Char('d') if ctrl && state.composer.is_empty() => vec![Effect::Quit],
        KeyCode::Char('l') if ctrl => vec![Effect::ClearAndRedraw],
        KeyCode::PageUp => {
            state.transcript.page_up(width, body);
            vec![Effect::Redraw]
        }
        KeyCode::PageDown => {
            state.transcript.page_down(width, body);
            vec![Effect::Redraw]
        }
        KeyCode::End if ctrl => {
            state.transcript.scroll_to_bottom();
            vec![Effect::Redraw]
        }
        KeyCode::F(12) => run_step(state),
        KeyCode::F(9) => vec![Effect::WriteStderr(
            "stderr: a stray line written by another thread".to_string(),
        )],
        _ => match state.composer.handle_key(key, now) {
            ComposerAction::Submitted(text) => {
                state.transcript.push(CellKind::User, &text);
                state.transcript.scroll_to_bottom();
                vec![Effect::Redraw]
            }
            ComposerAction::None => vec![Effect::Redraw],
        },
    }
}

pub mod run;
