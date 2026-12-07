use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;

use crate::composer::complete::TABLE;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tab {
    General,
    Commands,
    Custom,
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
}

pub fn list_rows(term_rows: usize, chrome: usize) -> usize {
    term_rows.saturating_sub(chrome).max(3)
}

impl HelpDialog {
    pub fn new() -> Self {
        Self {
            tab: Tab::General,
            top: 0,
        }
    }

    pub fn visible_entries(term_rows: usize) -> usize {
        (list_rows(term_rows, 12) / 2).max(2)
    }

    pub fn count(tab: Tab) -> usize {
        match tab {
            Tab::General | Tab::Custom => 0,
            Tab::Commands => TABLE.iter().filter(|c| !c.hidden).count(),
        }
    }

    pub fn key(&mut self, key: KeyEvent, term_rows: usize) -> Step {
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
        match key.code {
            KeyCode::Esc => Step::Done,
            KeyCode::Char('c') if ctrl => Step::Done,
            KeyCode::Tab | KeyCode::Right => {
                self.tab = match self.tab {
                    Tab::General => Tab::Commands,
                    Tab::Commands => Tab::Custom,
                    Tab::Custom => Tab::General,
                };
                self.top = 0;
                Step::Redraw
            }
            KeyCode::BackTab | KeyCode::Left => {
                self.tab = match self.tab {
                    Tab::General => Tab::Custom,
                    Tab::Commands => Tab::General,
                    Tab::Custom => Tab::Commands,
                };
                self.top = 0;
                Step::Redraw
            }
            KeyCode::Down => {
                if self.tab == Tab::General {
                    return Step::None;
                }
                if self.top + Self::visible_entries(term_rows) >= Self::count(self.tab) {
                    return Step::None;
                }
                self.top += 1;
                Step::Redraw
            }
            KeyCode::Up => {
                if self.tab == Tab::General || self.top == 0 {
                    return Step::None;
                }
                self.top -= 1;
                Step::Redraw
            }
            _ => Step::None,
        }
    }
}

impl Default for HelpDialog {
    fn default() -> Self {
        Self::new()
    }
}
