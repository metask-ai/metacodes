use std::cell::RefCell;

use ratatui::style::Color;
use ratatui::style::Modifier;
use ratatui::style::Style;
use textwrap::Options;
use unicode_width::UnicodeWidthStr;

use crate::text::wrapping::wrap_ranges_trim;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CellKind {
    User,
    Assistant,
    Code,
    Table,
    Notice,
}

#[derive(Debug, Clone)]
pub struct Cell {
    pub kind: CellKind,
    pub text: String,
    version: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Anchor {
    pub cell: usize,
    pub line: usize,
    pub byte: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VisualLine {
    pub cell: usize,
    pub line: usize,
    pub start: usize,
    pub prefix: &'static str,
    pub text: String,
    pub style: Style,
}

struct CellLayout {
    width: u16,
    version: u64,
    lines: Vec<VisualLine>,
}

#[derive(Default)]
pub struct Transcript {
    cells: Vec<Cell>,
    next_version: u64,
    anchor: Option<Anchor>,
    unseen: bool,
    layouts: RefCell<Vec<Option<CellLayout>>>,
}

pub struct Viewport {
    pub lines: Vec<VisualLine>,
    pub show_new_content_hint: bool,
}

impl Transcript {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cells(&self) -> &[Cell] {
        &self.cells
    }

    pub fn anchor(&self) -> Option<Anchor> {
        self.anchor
    }

    pub fn is_following(&self) -> bool {
        self.anchor.is_none()
    }

    pub fn has_unseen(&self) -> bool {
        self.unseen
    }

    fn bump(&mut self) -> u64 {
        self.next_version += 1;
        self.next_version
    }

    pub fn push(&mut self, kind: CellKind, text: &str) {
        let version = self.bump();
        self.cells.push(Cell {
            kind,
            text: text.to_string(),
            version,
        });
        self.note_new_content();
    }

    pub fn append_to_last(&mut self, text: &str) {
        let version = self.bump();
        match self.cells.last_mut() {
            Some(cell) => {
                cell.text.push_str(text);
                cell.version = version;
            }
            None => {
                self.cells.push(Cell {
                    kind: CellKind::Assistant,
                    text: text.to_string(),
                    version,
                });
            }
        }
        self.note_new_content();
    }

    fn note_new_content(&mut self) {
        if self.anchor.is_some() {
            self.unseen = true;
        }
    }

    fn ensure_layouts(&self, width: u16) {
        let mut layouts = self.layouts.borrow_mut();
        layouts.resize_with(self.cells.len(), || None);
        for (idx, cell) in self.cells.iter().enumerate() {
            let fresh =
                matches!(&layouts[idx], Some(l) if l.width == width && l.version == cell.version);
            if !fresh {
                layouts[idx] = Some(CellLayout {
                    width,
                    version: cell.version,
                    lines: layout_cell(idx, cell, width),
                });
            }
        }
    }

    pub fn visual_lines(&self, width: u16) -> Vec<VisualLine> {
        self.ensure_layouts(width);
        let layouts = self.layouts.borrow();
        layouts
            .iter()
            .flat_map(|l| l.as_ref().map(|l| l.lines.clone()).unwrap_or_default())
            .collect()
    }

    fn total_lines(&self, width: u16) -> usize {
        self.ensure_layouts(width);
        self.layouts
            .borrow()
            .iter()
            .map(|l| l.as_ref().map_or(0, |l| l.lines.len()))
            .sum()
    }

    fn index_of_anchor(&self, width: u16, anchor: Anchor) -> usize {
        self.ensure_layouts(width);
        let layouts = self.layouts.borrow();
        let mut offset = 0;
        for (idx, layout) in layouts.iter().enumerate() {
            let lines = layout.as_ref().map_or(&[][..], |l| &l.lines[..]);
            if idx == anchor.cell {
                let within = lines
                    .iter()
                    .rposition(|v| (v.line, v.start) <= (anchor.line, anchor.byte))
                    .unwrap_or(0);
                return offset + within;
            }
            offset += lines.len();
        }
        offset
    }

    fn anchor_at(&self, width: u16, index: usize) -> Option<Anchor> {
        self.ensure_layouts(width);
        let layouts = self.layouts.borrow();
        let mut remaining = index;
        for layout in layouts.iter().flatten() {
            if remaining < layout.lines.len() {
                let v = &layout.lines[remaining];
                return Some(Anchor {
                    cell: v.cell,
                    line: v.line,
                    byte: v.start,
                });
            }
            remaining -= layout.lines.len();
        }
        None
    }

    pub fn top_index(&self, width: u16, height: u16) -> usize {
        let total = self.total_lines(width);
        let bottom_top = total.saturating_sub(height as usize);
        match self.anchor {
            None => bottom_top,
            Some(anchor) => self.index_of_anchor(width, anchor).min(bottom_top),
        }
    }

    pub fn viewport(&self, width: u16, height: u16) -> Viewport {
        let show_hint = self.anchor.is_some() && self.unseen && height > 1;
        let body = if show_hint { height - 1 } else { height };
        let top = self.top_index(width, body);
        let all = self.visual_lines(width);
        let lines = all.into_iter().skip(top).take(body as usize).collect();
        Viewport {
            lines,
            show_new_content_hint: show_hint,
        }
    }

    pub fn page_up(&mut self, width: u16, height: u16) {
        let step = (height as usize).saturating_sub(1).max(1);
        let top = self.top_index(width, height);
        let next = top.saturating_sub(step);
        if let Some(anchor) = self.anchor_at(width, next) {
            if self.anchor.is_none() {
                self.unseen = false;
            }
            self.anchor = Some(anchor);
        }
    }

    pub fn page_down(&mut self, width: u16, height: u16) {
        if self.anchor.is_none() {
            return;
        }
        let step = (height as usize).saturating_sub(1).max(1);
        let total = self.total_lines(width);
        let bottom_top = total.saturating_sub(height as usize);
        let next = self.top_index(width, height) + step;
        if next >= bottom_top {
            self.scroll_to_bottom();
        } else if let Some(anchor) = self.anchor_at(width, next) {
            self.anchor = Some(anchor);
        }
    }

    pub fn scroll_to_bottom(&mut self) {
        self.anchor = None;
        self.unseen = false;
    }

    pub fn plain_lines(&self, width: u16) -> Vec<String> {
        self.visual_lines(width)
            .into_iter()
            .map(|v| format!("{}{}", v.prefix, v.text))
            .collect()
    }
}

fn style_for(kind: CellKind) -> Style {
    match kind {
        CellKind::User => Style::default().fg(Color::Cyan),
        CellKind::Assistant => Style::default(),
        CellKind::Code => Style::default().fg(Color::Yellow),
        CellKind::Table => Style::default().fg(Color::Green),
        CellKind::Notice => Style::default()
            .fg(Color::DarkGray)
            .add_modifier(Modifier::ITALIC),
    }
}

fn prefixes(kind: CellKind) -> (&'static str, &'static str) {
    match kind {
        CellKind::User => ("❯ ", "  "),
        CellKind::Assistant => ("", ""),
        CellKind::Code => ("  ", "  "),
        CellKind::Table => ("", ""),
        CellKind::Notice => ("", ""),
    }
}

fn layout_cell(idx: usize, cell: &Cell, width: u16) -> Vec<VisualLine> {
    let style = style_for(cell.kind);
    let (first_prefix, rest_prefix) = prefixes(cell.kind);
    let prefix_width = first_prefix.width().max(rest_prefix.width());
    let wrap_width = (width as usize).saturating_sub(prefix_width).max(1);
    let mut out = Vec::new();
    let mut first = true;
    for (line_idx, logical) in cell.text.split('\n').enumerate() {
        let ranges = if logical.is_empty() {
            std::iter::once(0..0).collect()
        } else {
            wrap_ranges_trim(logical, Options::new(wrap_width))
        };
        for range in ranges {
            let prefix = if first { first_prefix } else { rest_prefix };
            first = false;
            out.push(VisualLine {
                cell: idx,
                line: line_idx,
                start: range.start,
                prefix,
                text: logical[range].to_string(),
                style,
            });
        }
    }
    let gap_line = cell.text.split('\n').count();
    out.push(VisualLine {
        cell: idx,
        line: gap_line,
        start: 0,
        prefix: "",
        text: String::new(),
        style: Style::default(),
    });
    out
}
