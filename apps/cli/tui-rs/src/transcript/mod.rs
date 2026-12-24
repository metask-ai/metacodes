mod cell;
mod suggestion;
pub mod tool_card;

use std::cell::RefCell;

use ratatui::style::Style;
use ratatui::text::Span;
use textwrap::Options;
use unicode_width::UnicodeWidthChar;
use unicode_width::UnicodeWidthStr;

use crate::text::markdown::Spans;

pub use cell::Cell;
pub use cell::CellKind;
pub use cell::Logical;
pub use cell::ToolCell;
pub use cell::ToolOutcome;
pub use cell::Wrap;
pub use cell::hanging;

use crate::text::wrapping::wrap_ranges_trim;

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
    pub prefix: String,
    pub prefix_style: Style,
    pub text: String,
    pub spans: Spans,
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

    pub fn cells_mut(&mut self) -> &mut [Cell] {
        &mut self.cells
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

    pub fn version(&self) -> u64 {
        self.next_version
    }

    fn bump(&mut self) -> u64 {
        self.next_version += 1;
        self.next_version
    }

    pub fn push(&mut self, kind: CellKind, text: &str) -> usize {
        self.push_cell(Cell::new(kind, text))
    }

    pub fn push_cell(&mut self, mut cell: Cell) -> usize {
        cell.version = self.bump();
        self.cells.push(cell);
        self.note_new_content();
        self.cells.len() - 1
    }

    pub fn prepend_cell(&mut self, mut cell: Cell) {
        cell.version = self.bump();
        self.cells.insert(0, cell);
        self.layouts.borrow_mut().clear();
        self.note_new_content();
    }

    pub fn update<F: FnOnce(&mut Cell)>(&mut self, idx: usize, f: F) {
        let version = self.bump();
        if let Some(cell) = self.cells.get_mut(idx) {
            f(cell);
            cell.version = version;
            self.note_new_content();
        }
    }

    pub fn append_to(&mut self, idx: usize, text: &str) {
        self.update(idx, |cell| cell.text.push_str(text));
    }

    pub fn append_to_last(&mut self, text: &str) {
        match self.cells.len() {
            0 => {
                self.push(CellKind::Assistant, text);
            }
            n => self.append_to(n - 1, text),
        }
    }

    pub fn clear(&mut self) {
        self.bump();
        self.cells.clear();
        self.layouts.borrow_mut().clear();
        self.anchor = None;
        self.unseen = false;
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

    pub fn display_lines(&self, width: u16) -> usize {
        self.total_lines(width).saturating_sub(1)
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

    pub fn content_rows(&self, width: u16) -> usize {
        self.display_lines(width) + usize::from(self.anchor.is_some() && self.unseen)
    }

    pub fn reflow_index(&self, from: u16, index: usize, to: u16) -> usize {
        match self.anchor_at(from, index) {
            Some(anchor) => self.index_of_anchor(to, anchor),
            None => index,
        }
    }

    pub fn top_index(&self, width: u16, height: u16) -> usize {
        let total = self.display_lines(width);
        let bottom_top = total.saturating_sub(height as usize);
        match self.anchor {
            None => bottom_top,
            Some(anchor) => self.index_of_anchor(width, anchor).min(bottom_top),
        }
    }

    pub fn viewport(&self, width: u16, height: u16) -> Viewport {
        let show_hint = self.anchor.is_some() && self.unseen && height > 1;
        let body = if show_hint { height - 1 } else { height };
        let total = self.display_lines(width);
        let top = self.top_index(width, body);
        let all = self.visual_lines(width);
        let lines = all
            .into_iter()
            .take(total)
            .skip(top)
            .take(body as usize)
            .collect();
        Viewport {
            lines,
            show_new_content_hint: show_hint,
        }
    }

    pub fn page_up(&mut self, width: u16, height: u16) {
        let step = (height as usize).saturating_sub(1).max(1);
        self.scroll_up_by(width, height, step);
    }

    pub fn scroll_up_by(&mut self, width: u16, height: u16, step: usize) {
        let top = self.top_index(width, height);
        if top == 0 {
            return;
        }
        let next = top.saturating_sub(step);
        if let Some(anchor) = self.anchor_at(width, next) {
            if self.anchor.is_none() {
                self.unseen = false;
            }
            self.anchor = Some(anchor);
        }
    }

    pub fn page_down(&mut self, width: u16, height: u16) {
        let step = (height as usize).saturating_sub(1).max(1);
        self.scroll_down_by(width, height, step);
    }

    pub fn scroll_down_by(&mut self, width: u16, height: u16, step: usize) {
        if self.anchor.is_none() {
            return;
        }
        let total = self.display_lines(width);
        let bottom_top = total.saturating_sub(height as usize);
        let next = self.top_index(width, height) + step;
        if next >= bottom_top {
            self.scroll_to_bottom();
        } else if let Some(anchor) = self.anchor_at(width, next) {
            self.anchor = Some(anchor);
        }
    }

    pub fn hold_at(&mut self, anchor: Anchor) {
        self.anchor = Some(anchor);
        self.unseen = true;
    }

    pub fn awaits_result(&self, idx: usize) -> bool {
        self.cells
            .get(idx)
            .and_then(|cell| cell.tool.as_ref())
            .is_some_and(|tool| tool.unanswered)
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

fn char_ranges(text: &str, avail: usize) -> Vec<std::ops::Range<usize>> {
    let mut out = Vec::new();
    let mut start = 0;
    let mut used = 0;
    for (i, ch) in text.char_indices() {
        let w = ch.width().unwrap_or(0);
        if used + w > avail && i > start {
            out.push(start..i);
            start = i;
            used = 0;
        }
        used += w;
    }
    out.push(start..text.len());
    out
}

pub fn slice_spans(spans: &[Span<'_>], range: std::ops::Range<usize>) -> Spans {
    let mut out = Spans::new();
    let mut offset = 0;
    for span in spans {
        let len = span.content.len();
        let (s, e) = (offset, offset + len);
        offset = e;
        let lo = range.start.max(s);
        let hi = range.end.min(e);
        if lo < hi {
            out.push(Span::styled(
                span.content[lo - s..hi - s].to_string(),
                span.style,
            ));
        }
    }
    out
}

fn layout_cell(idx: usize, cell: &Cell, width: u16) -> Vec<VisualLine> {
    let logicals = cell.logical_lines(width);
    if logicals.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    for (line_idx, logical) in logicals.iter().enumerate() {
        let text = logical.text();
        let prefix_width = logical
            .first_prefix
            .width()
            .max(logical.rest_prefix.width());
        let wrap_width = (width as usize).saturating_sub(prefix_width).max(1);
        let ranges = if text.is_empty() {
            std::iter::once(0..0).collect::<Vec<_>>()
        } else {
            match logical.wrap {
                Wrap::None => std::iter::once(0..text.len()).collect(),
                Wrap::Word => wrap_ranges_trim(&text, Options::new(wrap_width)),
                Wrap::Char => char_ranges(&text, wrap_width),
            }
        };
        for (n, range) in ranges.into_iter().enumerate() {
            let prefix = if n == 0 {
                &logical.first_prefix
            } else {
                &logical.rest_prefix
            };
            out.push(VisualLine {
                cell: idx,
                line: line_idx,
                start: range.start,
                prefix: prefix.clone(),
                prefix_style: logical.prefix_style,
                text: text[range.clone()].to_string(),
                spans: slice_spans(&logical.spans, range),
            });
        }
    }
    out.push(VisualLine {
        cell: idx,
        line: logicals.len(),
        start: 0,
        prefix: String::new(),
        prefix_style: Style::default(),
        text: String::new(),
        spans: Spans::new(),
    });
    out
}
