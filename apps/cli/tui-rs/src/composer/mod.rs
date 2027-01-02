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

use std::path::Path;
use std::path::PathBuf;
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
use paste_burst::EnterDecision;
use paste_burst::FlushResult;
use paste_burst::HeldEnter;
use paste_burst::NewlineAt;
use paste_burst::PasteBurst;
pub(crate) use textarea::TAB_COLUMNS;
use textarea::TextArea;
use textarea::TextAreaState;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ComposerAction {
    None,
    Submitted(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Flushed {
    Idle,
    Changed,
    Submitted(String),
}

pub const UNDO_MAX_DEPTH: usize = 50;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LastOp {
    None,
    Char,
    Other,
}

#[derive(Debug, Clone, PartialEq)]
struct Snapshot {
    text: String,
    cursor: usize,
    shell: bool,
    elements: Vec<text_element::TextElement>,
}

pub struct Composer {
    textarea: TextArea,
    state: std::cell::Cell<TextAreaState>,
    paste_burst: PasteBurst,
    paste_root: Option<PathBuf>,
    folded: Vec<usize>,
    undo: Vec<Snapshot>,
    last_op: LastOp,
    shell: bool,
    mode_restored: Option<bool>,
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
            paste_root: None,
            folded: Vec::new(),
            undo: Vec::new(),
            last_op: LastOp::None,
            shell: false,
            mode_restored: None,
        }
    }

    pub fn undo_depth(&self) -> usize {
        self.undo.len()
    }

    fn snapshot(&self) -> Snapshot {
        Snapshot {
            text: self.textarea.text().to_string(),
            cursor: self.textarea.cursor(),
            shell: self.shell,
            elements: self.textarea.text_elements(),
        }
    }

    fn record(&mut self, before: Snapshot, typed: bool) {
        if before.text == self.textarea.text() && before.shell == self.shell {
            if !typed {
                self.last_op = LastOp::Other;
            }
            return;
        }
        if !typed || self.last_op != LastOp::Char {
            self.push_undo(before);
        }
        self.last_op = if typed { LastOp::Char } else { LastOp::Other };
    }

    fn push_undo(&mut self, entry: Snapshot) {
        if self.undo.len() >= UNDO_MAX_DEPTH {
            self.undo.remove(0);
        }
        self.undo.push(entry);
    }

    fn clear_undo(&mut self) {
        self.undo.clear();
        self.last_op = LastOp::None;
    }

    fn undo(&mut self) {
        self.last_op = LastOp::Other;
        if let Some(entry) = self.undo.pop() {
            self.textarea
                .set_text_with_elements(&entry.text, &entry.elements);
            self.textarea.set_cursor(entry.cursor.min(entry.text.len()));
            if entry.shell != self.shell {
                self.mode_restored = Some(entry.shell);
            }
            self.shell = entry.shell;
        }
    }

    pub fn take_mode_restored(&mut self) -> Option<bool> {
        self.mode_restored.take()
    }

    pub fn set_shell_raw(&mut self, shell: bool) {
        self.shell = shell;
    }

    pub fn apply_draft(&mut self, text: &str, cursor: usize, shell: bool) {
        let before = self.snapshot();
        if before.text != text || before.shell != shell {
            self.push_undo(before);
        }
        self.last_op = LastOp::Other;
        if self.textarea.text() != text {
            self.textarea.set_text_clearing_elements(text);
        }
        self.textarea.set_cursor(cursor.min(text.len()));
        self.shell = shell;
    }

    pub fn replace_range_recorded(
        &mut self,
        range: std::ops::Range<usize>,
        with: &str,
        cursor: usize,
    ) {
        let before = self.snapshot();
        self.textarea.replace_range(range, with);
        self.textarea.set_cursor(cursor);
        self.record(before, false);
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
        self.clear_undo();
    }

    pub fn set_text_with_pastes(&mut self, text: &str, session_pastes: &[usize]) {
        let elements: Vec<text_element::TextElement> =
            paste::placeholder_ranges(text, session_pastes)
                .into_iter()
                .map(|range| text_element::TextElement::new(range.into(), None))
                .collect();
        self.textarea.set_text_with_elements(text, &elements);
        self.textarea.set_cursor(text.len());
        self.clear_undo();
    }

    pub fn set_cursor(&mut self, pos: usize) {
        self.textarea.set_cursor(pos);
    }

    pub fn is_empty(&self) -> bool {
        self.textarea.is_empty()
    }

    pub fn burst_pending(&self) -> bool {
        self.paste_burst.is_active() || self.paste_burst.holds_enter()
    }

    pub fn burst_continues_at(&self, now: Instant) -> bool {
        self.paste_burst.continues_at(now)
    }

    pub fn note_escape(&mut self, now: Instant) {
        self.paste_burst.note_escape(now);
    }

    pub fn escape_is_pasted_at(&self, now: Instant) -> bool {
        self.paste_burst.continues_at(now) || self.paste_burst.in_char_stream(now)
    }

    pub fn flush_delay() -> Duration {
        PasteBurst::recommended_flush_delay()
    }

    pub fn desired_height(&self, width: u16) -> u16 {
        self.textarea.desired_height(width)
    }

    pub fn cursor_row(&self, width: u16) -> (usize, usize) {
        self.textarea.cursor_visual_row(width)
    }

    pub fn render(&self, area: Rect, buf: &mut Buffer) {
        let mut state = self.state.get();
        StatefulWidgetRef::render_ref(&(&self.textarea), area, buf, &mut state);
        self.state.set(state);
    }

    pub fn cursor_pos(&self, area: Rect) -> Option<(u16, u16)> {
        self.textarea.cursor_pos_with_state(area, self.state.get())
    }

    pub fn tab_cells(&self, area: Rect) -> Vec<(u16, u16)> {
        self.textarea.tab_cells(area, self.state.get())
    }

    pub fn flush_burst(&mut self, now: Instant) {
        if self.paste_burst.holds_enter() {
            self.paste_burst.drop_held_enter();
            self.insert_newline(now);
        }
        self.flush_burst_before_other_input();
    }

    pub fn handle_paste(&mut self, pasted: String, now: Instant) {
        self.flush_burst(now);
        let before = self.snapshot();
        self.insert_paste(pasted);
        self.record(before, false);
    }

    fn insert_paste(&mut self, pasted: String) {
        self.textarea
            .insert_str(&paste::with_line_feeds(paste::without_escapes(pasted)));
        self.paste_burst.clear_after_explicit_paste();
    }

    pub fn fold_large_bursts_into(&mut self, root: Option<&Path>) {
        if self.paste_root.as_deref() != root {
            self.paste_root = root.map(Path::to_path_buf);
        }
    }

    pub fn take_folded(&mut self) -> Vec<usize> {
        std::mem::take(&mut self.folded)
    }

    pub fn flush_paste_burst_if_due(&mut self, now: Instant) -> Flushed {
        if self.paste_burst.held_enter_due(now) {
            match self.paste_burst.settle_held_enter(now) {
                Some(HeldEnter::Newline) => self.insert_newline(now),
                _ => {
                    return match self.release_held_enter() {
                        ComposerAction::Submitted(text) => Flushed::Submitted(text),
                        ComposerAction::None => Flushed::Changed,
                    };
                }
            }
        }
        match self.paste_burst.flush_if_due(now) {
            FlushResult::Paste(pasted) => {
                self.insert_burst(pasted);
                Flushed::Changed
            }
            FlushResult::Typed('\x1b') => Flushed::Idle,
            FlushResult::Typed(ch) => {
                let before = self.snapshot();
                self.textarea.insert_str(ch.to_string().as_str());
                self.record(before, true);
                Flushed::Changed
            }
            FlushResult::None => Flushed::Idle,
        }
    }

    fn insert_burst(&mut self, pasted: String) {
        let before = self.snapshot();
        let text = paste::with_line_feeds(paste::without_escapes(pasted));
        let stored = match &self.paste_root {
            Some(root) if paste::is_large(&text) => paste::store(root, &text),
            _ => None,
        };
        match stored {
            Some(placeholder) => {
                self.folded.extend(paste::placeholder_id(&placeholder));
                self.textarea.insert_element(&placeholder);
            }
            None => self.textarea.insert_str(&text),
        }
        self.paste_burst.clear_after_burst_flush();
        self.record(before, false);
    }

    fn release_held_enter(&mut self) -> ComposerAction {
        if let Some(pasted) = self.paste_burst.flush_before_modified_input() {
            self.insert_burst(pasted);
        }
        self.paste_burst.clear_window_after_non_char();
        let before = self.snapshot();
        let action = self.submit_draft();
        if matches!(action, ComposerAction::Submitted(_)) {
            self.clear_undo();
        } else {
            self.record(before, false);
        }
        action
    }

    pub fn handle_placeholder(&mut self, placeholder: String, now: Instant) {
        self.flush_burst(now);
        let before = self.snapshot();
        self.textarea.insert_element(&placeholder);
        self.paste_burst.clear_after_explicit_paste();
        self.record(before, false);
    }

    fn insert_newline(&mut self, now: Instant) {
        if let NewlineAt::Buffer = self.paste_burst.take_newline(now) {
            return;
        }
        let before = self.snapshot();
        self.textarea.insert_str("\n");
        self.record(before, false);
    }

    fn backslash_ends_cursor_line(&self) -> bool {
        let cursor = self.textarea.cursor();
        let bytes = self.textarea.text().as_bytes();
        cursor > 0 && bytes[cursor - 1] == b'\\' && bytes.get(cursor).is_none_or(|&b| b == b'\n')
    }

    pub fn handle_key(&mut self, key: KeyEvent, now: Instant) -> ComposerAction {
        if !matches!(key.kind, KeyEventKind::Press | KeyEventKind::Repeat) {
            return ComposerAction::None;
        }
        let mut released = match self.flush_paste_burst_if_due(now) {
            Flushed::Submitted(text) => Some(text),
            Flushed::Idle | Flushed::Changed => None,
        };
        match self.paste_burst.settle_held_enter(now) {
            Some(HeldEnter::Newline) => self.insert_newline(now),
            Some(HeldEnter::Submit) => {
                if let ComposerAction::Submitted(text) = self.release_held_enter() {
                    released = Some(text);
                }
            }
            None => {}
        }
        let action = self.handle_live_key(key, now);
        match released {
            Some(text) => ComposerAction::Submitted(text),
            None => action,
        }
    }

    fn handle_live_key(&mut self, key: KeyEvent, now: Instant) -> ComposerAction {
        if is_undo_key(&key) {
            self.flush_burst_before_other_input();
            self.undo();
            self.paste_burst.clear_window_after_non_char();
            return ComposerAction::None;
        }
        let typed = matches!(key.code, KeyCode::Char(_)) && !has_ctrl_or_alt(key.modifiers);
        if !typed && !is_submit_key(&key) {
            self.flush_burst_before_other_input();
        }
        let before = self.snapshot();
        let action = self.edit(key, now);
        if matches!(action, ComposerAction::Submitted(_)) {
            self.clear_undo();
        } else {
            self.record(before, typed);
        }
        action
    }

    fn edit(&mut self, key: KeyEvent, now: Instant) -> ComposerAction {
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
            if self.handle_plain_char(ch, now) || ch == '\x1b' {
                return ComposerAction::None;
            }
        } else if let Some(pasted) = self.paste_burst.flush_before_modified_input() {
            self.insert_burst(pasted);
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
            self.insert_burst(pasted);
        }
    }

    fn handle_enter(&mut self, now: Instant) -> ComposerAction {
        match self.paste_burst.on_enter(now) {
            EnterDecision::Newline => {
                self.insert_newline(now);
                ComposerAction::None
            }
            EnterDecision::Hold => ComposerAction::None,
            EnterDecision::Submit => self.submit_draft(),
        }
    }

    fn submit_draft(&mut self) -> ComposerAction {
        if self.backslash_ends_cursor_line() {
            let cursor = self.textarea.cursor();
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
            if let Some(held) = self
                .paste_burst
                .take_pending_first_char()
                .filter(|&held| held != '\x1b')
            {
                self.textarea.insert_str(held.encode_utf8(&mut [0; 4]));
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
        let grab = if ch == '\x1b' {
            Some(
                self.paste_burst
                    .begin_buffer_for_escape(now, before, retro_chars),
            )
        } else {
            self.paste_burst
                .decide_begin_buffer(now, before, retro_chars)
        };
        if let Some(grab) = grab {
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

fn is_undo_key(key: &KeyEvent) -> bool {
    let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
    match key.code {
        KeyCode::Char('_' | '7' | '/') => ctrl,
        KeyCode::Char('-') => ctrl && key.modifiers.contains(KeyModifiers::SHIFT),
        _ => false,
    }
}

fn is_newline_key(key: &KeyEvent) -> bool {
    match key.code {
        KeyCode::Enter => key
            .modifiers
            .intersects(KeyModifiers::SHIFT | KeyModifiers::ALT | KeyModifiers::CONTROL),
        KeyCode::Char('j') => key.modifiers == KeyModifiers::CONTROL,
        _ => false,
    }
}

fn is_submit_key(key: &KeyEvent) -> bool {
    match key.code {
        KeyCode::Enter => true,
        KeyCode::Char('m') => key.modifiers == KeyModifiers::CONTROL,
        _ => false,
    }
}

pub fn normalize_key(mut key: KeyEvent) -> KeyEvent {
    if key.modifiers == KeyModifiers::CONTROL {
        let plain = match key.code {
            KeyCode::Char('[') => Some(KeyCode::Esc),
            KeyCode::Char('i') => Some(KeyCode::Tab),
            _ => None,
        };
        if let Some(code) = plain {
            key.code = code;
            key.modifiers = KeyModifiers::NONE;
            return key;
        }
    }
    if let KeyCode::Char(c) = key.code
        && c.is_ascii_uppercase()
        && key
            .modifiers
            .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT)
        && !key_hint::is_altgr(key.modifiers)
    {
        key.code = KeyCode::Char(c.to_ascii_lowercase());
        key.modifiers.remove(KeyModifiers::SHIFT);
    }
    key
}
