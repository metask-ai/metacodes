use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;

use crate::composer::complete::SlashCmd;
use crate::composer::complete::TABLE;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tab {
    General,
    Commands,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Step {
    None,
    Redraw,
    Done,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HelpDialog {
    pub tab: Tab,
    pub top: usize,
    pub preview: u64,
}

pub fn list_rows(term_rows: usize, chrome: usize) -> usize {
    term_rows.saturating_sub(chrome).max(3)
}

impl HelpDialog {
    pub fn new(preview: u64) -> Self {
        Self {
            tab: Tab::General,
            top: 0,
            preview,
        }
    }

    pub fn commands(&self) -> impl Iterator<Item = &'static SlashCmd> + '_ {
        TABLE.iter().filter(|c| c.listed(self.preview))
    }

    pub fn visible_entries(term_rows: usize) -> usize {
        (list_rows(term_rows, 12) / 2).max(2)
    }

    pub fn visible_entries_for(term_rows: usize, term_cols: usize) -> usize {
        if term_cols >= 80 {
            return Self::visible_entries(term_rows);
        }
        let footer_rows = if term_cols <= 24 { 4 } else { 2 };
        let limit = term_rows.saturating_sub(1).max(1);
        let room = limit.saturating_sub(footer_rows);
        let body_room = if room >= 5 { room - 3 } else { room };
        (body_room / 2).max(1)
    }

    pub fn count(&self) -> usize {
        match self.tab {
            Tab::General => 0,
            Tab::Commands => self.commands().count(),
        }
    }

    pub fn key(&mut self, key: KeyEvent, term_rows: usize) -> Step {
        self.key_for(key, term_rows, 80)
    }

    pub fn key_for(&mut self, key: KeyEvent, term_rows: usize, term_cols: usize) -> Step {
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
        match key.code {
            KeyCode::Esc => Step::Done,
            KeyCode::Char('c') if ctrl => Step::Done,
            KeyCode::Tab | KeyCode::Right | KeyCode::BackTab | KeyCode::Left => {
                self.tab = match self.tab {
                    Tab::General => Tab::Commands,
                    Tab::Commands => Tab::General,
                };
                self.top = 0;
                Step::Redraw
            }
            KeyCode::Down => {
                if self.tab == Tab::General {
                    return Step::None;
                }
                let visible = Self::visible_entries_for(term_rows, term_cols);
                self.top = self.top.min(self.count().saturating_sub(visible));
                if self.top + visible >= self.count() {
                    return Step::None;
                }
                self.top += 1;
                Step::Redraw
            }
            KeyCode::Up => {
                if self.tab == Tab::General {
                    return Step::None;
                }
                let visible = Self::visible_entries_for(term_rows, term_cols);
                self.top = self.top.min(self.count().saturating_sub(visible));
                if self.top == 0 {
                    return Step::None;
                }
                self.top -= 1;
                Step::Redraw
            }
            _ => Step::None,
        }
    }
}
