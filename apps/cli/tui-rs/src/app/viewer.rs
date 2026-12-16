use std::collections::HashMap;
use std::time::Duration;
use std::time::Instant;

use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use ratatui::style::Style;
use ratatui::text::Span;

use crate::kernel::event::SavedBlock;
use crate::kernel::event::SavedMessage;
use crate::transcript::Cell;
use crate::transcript::CellKind;
use crate::transcript::Logical;
use crate::transcript::Transcript;
use crate::transcript::Wrap;
use crate::transcript::hanging;
use crate::transcript::tool_card;
use crate::view::theme;

pub const FOOTER: &str = "  Showing detailed transcript · ↑↓ scroll · q / Esc to close";
pub const FOOTER_ROWS: usize = 2;
pub const REOPEN_DEBOUNCE: Duration = Duration::from_millis(120);

pub struct Viewer {
    pub doc: Transcript,
    pub top: Option<usize>,
    pub width: u16,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Step {
    None,
    Redraw,
    Done,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Debounce {
    pub last: Option<Instant>,
    pub idle: bool,
}

impl Debounce {
    pub fn note_and_suppress(&mut self, now: Instant) -> bool {
        let suppress = match self.last {
            None => false,
            Some(prev) => !self.idle || now.duration_since(prev) < REOPEN_DEBOUNCE,
        };
        self.last = Some(now);
        self.idle = false;
        suppress
    }

    pub fn note_closed(&mut self, now: Instant) {
        self.last = Some(now);
        self.idle = false;
    }

    pub fn note_idle(&mut self) {
        self.idle = true;
    }
}

fn indented(mut lines: Vec<Logical>) -> Vec<Logical> {
    for l in &mut lines {
        l.first_prefix = format!("  {}", l.first_prefix);
        l.rest_prefix = format!("  {}", l.rest_prefix);
    }
    lines
}

fn dim_line(text: String) -> Logical {
    Logical::spans(
        "",
        "",
        Style::default(),
        vec![Span::styled(text, theme::dim())],
        Wrap::Char,
    )
}

pub fn message_lines(
    m: &SavedMessage,
    calls: &HashMap<String, (String, String)>,
    width: u16,
) -> Vec<Logical> {
    let mut out = Vec::new();
    for b in &m.blocks {
        out.extend(block_lines(m, b, calls, width));
    }
    out
}

fn block_lines(
    m: &SavedMessage,
    b: &SavedBlock,
    calls: &HashMap<String, (String, String)>,
    width: u16,
) -> Vec<Logical> {
    match b.kind.as_str() {
        "text" if m.role == "assistant" => {
            Cell::new(CellKind::Assistant, &b.text).assistant_lines(width)
        }
        "text" => {
            let text = super::strip_host_context(&b.text);
            if b.host_injected || m.origin == "host" || text.trim().is_empty() {
                return Vec::new();
            }
            let text = crate::commands::macros::command_for(text).unwrap_or(text);
            hanging(text, "❯ ", theme::accent(), Style::default())
        }
        "tool_use" => indented(tool_card::start_lines(&b.name, &b.input)),
        "tool_result" => {
            let (name, input) = calls
                .get(&b.tool_use_id)
                .map(|(n, i)| (n.as_str(), i.as_str()))
                .unwrap_or(("", "{}"));
            indented(tool_card::result_lines(
                name,
                input,
                &b.content,
                b.is_error,
                0,
                tool_card::Opts {
                    cols: width.saturating_sub(2),
                    verbose: false,
                    transcript: true,
                },
            ))
        }
        "thinking" => {
            let mut out = vec![Logical::spans(
                "  ",
                "  ",
                Style::default(),
                vec![Span::styled("✻ thinking", theme::dim())],
                Wrap::None,
            )];
            out.extend(b.thinking.split('\n').map(|l| dim_line(format!("    {l}"))));
            out
        }
        "image" => vec![dim_line(format!(
            "  ❯ [image {}, {} bytes base64]",
            b.media_type,
            b.data.len()
        ))],
        _ => Vec::new(),
    }
}

impl Viewer {
    pub fn build(messages: &[SavedMessage], width: u16) -> Self {
        let calls: HashMap<String, (String, String)> = messages
            .iter()
            .flat_map(|m| m.blocks.iter())
            .filter(|b| b.kind == "tool_use")
            .map(|b| (b.id.clone(), (b.name.clone(), b.input.clone())))
            .collect();
        let mut doc = Transcript::new();
        for m in messages {
            doc.push_cell(Cell::lines(message_lines(m, &calls, width)));
        }
        Self {
            doc,
            top: None,
            width,
        }
    }

    pub fn resize(&mut self, width: u16) {
        if let Some(top) = self.top {
            self.top = Some(self.doc.reflow_index(self.width, top, width));
        }
        self.width = width;
    }

    pub fn view_rows(height: u16) -> usize {
        (height as usize).saturating_sub(FOOTER_ROWS).max(1)
    }

    pub fn total(&self, width: u16) -> usize {
        self.doc.visual_lines(width).len()
    }

    pub fn max_top(&self, width: u16, height: u16) -> usize {
        self.total(width).saturating_sub(Self::view_rows(height))
    }

    pub fn top(&self, width: u16, height: u16) -> usize {
        let max = self.max_top(width, height);
        self.top.unwrap_or(max).min(max)
    }

    pub fn prompts(&self, width: u16) -> Vec<usize> {
        self.doc
            .visual_lines(width)
            .iter()
            .enumerate()
            .filter(|(_, v)| v.prefix.contains("❯ "))
            .map(|(i, _)| i)
            .collect()
    }

    pub fn scroll_by(&mut self, lines: isize, width: u16, height: u16) -> Step {
        let max = self.max_top(width, height);
        let top = self.top(width, height);
        let next = if lines < 0 {
            top.saturating_sub(lines.unsigned_abs())
        } else {
            (top + lines.unsigned_abs()).min(max)
        };
        if next == top {
            return Step::None;
        }
        self.top = Some(next);
        Step::Redraw
    }

    pub fn key(&mut self, key: KeyEvent, width: u16, height: u16) -> Step {
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
        let alt = key.modifiers.contains(KeyModifiers::ALT);
        let shift = key.modifiers.contains(KeyModifiers::SHIFT);
        let max = self.max_top(width, height);
        let view = Self::view_rows(height);
        let top = self.top(width, height);
        let next = match key.code {
            KeyCode::Esc | KeyCode::Char('q') if !ctrl && !alt => return Step::Done,
            KeyCode::Char('c') if ctrl => return Step::Done,
            KeyCode::Char(_) if ctrl || alt => return Step::None,
            KeyCode::Up | KeyCode::Char('k') => top.saturating_sub(1),
            KeyCode::Down | KeyCode::Char('j') => (top + 1).min(max),
            KeyCode::Char(' ') => (top + view).min(max),
            KeyCode::PageUp => top.saturating_sub(view),
            KeyCode::PageDown => (top + view).min(max),
            KeyCode::Char('g') if !shift => 0,
            KeyCode::Char('G') => max,
            KeyCode::Char('d') => (top + view / 2).min(max),
            KeyCode::Char('u') => top.saturating_sub(view / 2),
            KeyCode::Char('}') => {
                let prompts = self.prompts(width);
                prompts
                    .iter()
                    .copied()
                    .find(|p| *p > top)
                    .unwrap_or(top)
                    .min(max)
            }
            KeyCode::Char('{') => {
                let prompts = self.prompts(width);
                prompts
                    .iter()
                    .copied()
                    .take_while(|p| *p < top)
                    .last()
                    .unwrap_or(0)
            }
            _ => return Step::None,
        };
        if next == top {
            return Step::None;
        }
        self.top = Some(next);
        Step::Redraw
    }
}
