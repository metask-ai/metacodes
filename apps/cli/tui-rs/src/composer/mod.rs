mod catalog;
pub mod complete;
pub mod history;
mod key_hint;
pub mod paste;
#[allow(dead_code, clippy::all)]
mod paste_burst;
mod text_element;
#[allow(dead_code, clippy::all)]
mod textarea;

use std::time::Duration;
use std::time::Instant;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use ratatui::widgets::StatefulWidgetRef;

use key_hint::has_ctrl_or_alt;
use paste_burst::CharDecision;
use paste_burst::FlushResult;
use paste_burst::PasteBurst;
use textarea::TextArea;
use textarea::TextAreaState;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ComposerAction {
    None,
    Submitted(String),
}

pub struct Composer {
    textarea: TextArea,
    state: std::cell::Cell<TextAreaState>,
    paste_burst: PasteBurst,
}

impl Default for Composer {
    fn default() -> Self {
        Self::new()
    }
}

impl Composer {
    pub fn new() -> Self {
        Self {
            textarea: TextArea::new(),
            state: std::cell::Cell::new(TextAreaState::default()),
            paste_burst: PasteBurst::default(),
        }
    }

    pub fn text(&self) -> &str {
        self.textarea.text()
    }

    pub fn cursor(&self) -> usize {
        self.textarea.cursor()
    }

    pub fn set_text(&mut self, text: &str) {
        self.textarea.set_text_clearing_elements(text);
        self.textarea.set_cursor(text.len());
    }

    pub fn set_cursor(&mut self, pos: usize) {
        self.textarea.set_cursor(pos);
    }

    pub fn is_empty(&self) -> bool {
        self.textarea.is_empty()
    }

    pub fn burst_pending(&self) -> bool {
        self.paste_burst.is_active()
    }

    pub fn flush_delay() -> Duration {
        PasteBurst::recommended_flush_delay()
    }

    pub fn desired_height(&self, width: u16) -> u16 {
        self.textarea.desired_height(width)
    }

    pub fn render(&self, area: Rect, buf: &mut Buffer) {
        let mut state = self.state.get();
        StatefulWidgetRef::render_ref(&(&self.textarea), area, buf, &mut state);
        self.state.set(state);
    }

    pub fn cursor_pos(&self, area: Rect) -> Option<(u16, u16)> {
        self.textarea.cursor_pos_with_state(area, self.state.get())
    }

    pub fn handle_paste(&mut self, pasted: String) {
        let normalized = pasted.replace("\r\n", "\n").replace('\r', "\n");
        self.textarea.insert_str(&normalized);
        self.paste_burst.clear_after_explicit_paste();
    }

    pub fn flush_paste_burst_if_due(&mut self, now: Instant) -> bool {
        match self.paste_burst.flush_if_due(now) {
            FlushResult::Paste(pasted) => {
                self.handle_paste(pasted);
                true
            }
            FlushResult::Typed(ch) => {
                self.textarea.insert_str(ch.to_string().as_str());
                true
            }
            FlushResult::None => false,
        }
    }

    pub fn handle_key(&mut self, key: KeyEvent, now: Instant) -> ComposerAction {
        if !matches!(key.kind, KeyEventKind::Press | KeyEventKind::Repeat) {
            return ComposerAction::None;
        }
        self.flush_paste_burst_if_due(now);
        if is_newline_key(&key) {
            self.flush_burst_before_other_input();
            self.textarea.insert_str("\n");
            self.paste_burst.clear_window_after_non_char();
            return ComposerAction::None;
        }
        if is_submit_key(&key) {
            return self.handle_enter(now);
        }
        if let KeyCode::Char(ch) = key.code
            && !has_ctrl_or_alt(key.modifiers)
        {
            if self.handle_plain_char(ch, now) {
                return ComposerAction::None;
            }
        } else if let Some(pasted) = self.paste_burst.flush_before_modified_input() {
            self.handle_paste(pasted);
        }
        self.textarea.input(key);
        match key.code {
            KeyCode::Char(_) if has_ctrl_or_alt(key.modifiers) => {
                self.paste_burst.clear_window_after_non_char();
            }
            KeyCode::Char(_) => {}
            _ => self.paste_burst.clear_window_after_non_char(),
        }
        ComposerAction::None
    }

    fn flush_burst_before_other_input(&mut self) {
        if let Some(pasted) = self.paste_burst.flush_before_modified_input() {
            self.handle_paste(pasted);
        }
    }

    fn handle_enter(&mut self, now: Instant) -> ComposerAction {
        if self.paste_burst.is_active() && self.paste_burst.append_newline_if_active(now) {
            return ComposerAction::None;
        }
        if self
            .paste_burst
            .newline_should_insert_instead_of_submit(now)
        {
            self.textarea.insert_str("\n");
            self.paste_burst.extend_window(now);
            return ComposerAction::None;
        }
        let cursor = self.textarea.cursor();
        if cursor > 0 && self.textarea.text().as_bytes()[cursor - 1] == b'\\' {
            self.textarea.replace_range(cursor - 1..cursor, "\n");
            return ComposerAction::None;
        }
        if self.textarea.text().trim().is_empty() {
            return ComposerAction::None;
        }
        let text = self.textarea.text().to_string();
        self.textarea.set_text_clearing_elements("");
        self.state.set(TextAreaState::default());
        ComposerAction::Submitted(text)
    }

    fn handle_plain_char(&mut self, ch: char, now: Instant) -> bool {
        if !ch.is_ascii() {
            if self.paste_burst.try_append_char_if_active(ch, now) {
                return true;
            }
            if let Some(decision) = self.paste_burst.on_plain_char_no_hold(now) {
                match decision {
                    CharDecision::BufferAppend => {
                        self.paste_burst.append_char_to_buffer(ch, now);
                        return true;
                    }
                    CharDecision::BeginBuffer { retro_chars } => {
                        if self.begin_retro_buffer(ch, retro_chars as usize, now) {
                            return true;
                        }
                    }
                    CharDecision::RetainFirstChar | CharDecision::BeginBufferFromPending => {}
                }
            }
            return false;
        }
        match self.paste_burst.on_plain_char(ch, now) {
            CharDecision::BufferAppend | CharDecision::BeginBufferFromPending => {
                self.paste_burst.append_char_to_buffer(ch, now);
                true
            }
            CharDecision::RetainFirstChar => true,
            CharDecision::BeginBuffer { retro_chars } => {
                self.begin_retro_buffer(ch, retro_chars as usize, now)
            }
        }
    }

    fn begin_retro_buffer(&mut self, ch: char, retro_chars: usize, now: Instant) -> bool {
        let text = self.textarea.text();
        let mut cur = self.textarea.cursor().min(text.len());
        while !text.is_char_boundary(cur) {
            cur -= 1;
        }
        let before = &text[..cur];
        if let Some(grab) = self
            .paste_burst
            .decide_begin_buffer(now, before, retro_chars)
        {
            if !grab.grabbed.is_empty() {
                self.textarea.replace_range(grab.start_byte..cur, "");
            }
            self.paste_burst.append_char_to_buffer(ch, now);
            true
        } else {
            false
        }
    }
}

fn is_newline_key(key: &KeyEvent) -> bool {
    key.code == KeyCode::Enter
        && (key.modifiers.contains(KeyModifiers::SHIFT)
            || key.modifiers.contains(KeyModifiers::ALT))
}

fn is_submit_key(key: &KeyEvent) -> bool {
    match key.code {
        KeyCode::Enter => true,
        KeyCode::Char('j' | 'm') => key.modifiers == KeyModifiers::CONTROL,
        _ => false,
    }
}
