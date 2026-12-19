use std::collections::BTreeMap;
use std::io;
use std::io::Write;

use ratatui::backend::Backend;
use ratatui::backend::ClearType;
use ratatui::backend::CrosstermBackend;
use ratatui::backend::WindowSize;
use ratatui::buffer::Buffer;
use ratatui::buffer::Cell;
use ratatui::buffer::CellWidth;
use ratatui::layout::Position;
use ratatui::layout::Rect;
use ratatui::layout::Size;

use crate::view::hyperlink;

pub const ERASE_REST: &str = "\x1b[K";

pub struct RowBackend<W: Write> {
    inner: CrosstermBackend<W>,
    shown: Buffer,
    fixed: Option<Size>,
    width: std::cell::Cell<Option<u16>>,
}

#[derive(Default)]
struct Run {
    steps: Vec<(u16, u16, u16)>,
    at: Option<(u16, u16)>,
    lead: u16,
}

impl Run {
    fn print(&mut self, shown: &Buffer, x: u16, y: u16) {
        if matches!(self.at, Some((cx, cy)) if cy == y && x < cx) {
            return;
        }
        let lead = if self.at == Some((x, y)) {
            self.lead + 1
        } else {
            x
        };
        self.steps.push((lead, y, x));
        self.lead = lead;
        self.at = Some((x.saturating_add(shown[(x, y)].cell_width().max(1)), y));
    }
}

pub fn visible_symbol(symbol: &str) -> &str {
    let Some(rest) = symbol.strip_prefix(hyperlink::OPEN_PREFIX) else {
        return symbol;
    };
    let Some(start) = rest.find(hyperlink::OPEN_SUFFIX) else {
        return symbol;
    };
    let inner = &rest[start + hyperlink::OPEN_SUFFIX.len()..];
    inner.strip_suffix(hyperlink::CLOSE).unwrap_or(inner)
}

pub fn width_in_doubt(symbol: &str) -> bool {
    visible_symbol(symbol).len() > 1
}

fn row_in_doubt(buf: &Buffer, y: u16) -> bool {
    let area = buf.area;
    y < area.bottom() && (area.left()..area.right()).any(|x| width_in_doubt(buf[(x, y)].symbol()))
}

fn row_end(buf: &Buffer, y: u16) -> Option<u16> {
    let area = buf.area;
    (area.left()..area.right())
        .rev()
        .find(|&x| buf[(x, y)] != Cell::EMPTY)
}

impl<W: Write> RowBackend<W> {
    pub fn new(writer: W) -> Self {
        Self {
            inner: CrosstermBackend::new(writer),
            shown: Buffer::empty(Rect::ZERO),
            fixed: None,
            width: std::cell::Cell::new(None),
        }
    }

    pub fn with_size(writer: W, size: Size) -> Self {
        Self {
            fixed: Some(size),
            ..Self::new(writer)
        }
    }

    fn reaches_right_edge(&self, run: &Run) -> bool {
        match (self.width.get(), run.at) {
            (Some(width), Some((x, _))) => x >= width,
            _ => false,
        }
    }

    fn forget(&mut self) {
        self.shown = Buffer::empty(Rect::new(0, 0, self.shown.area.width, 0));
    }

    fn cover(&mut self, width: u16, height: u16) {
        let area = self.shown.area;
        if width <= area.width && height <= area.height {
            return;
        }
        let mut grown = Buffer::empty(Rect::new(
            0,
            0,
            width.max(area.width),
            height.max(area.height),
        ));
        for y in area.top()..area.bottom() {
            for x in area.left()..area.right() {
                grown[(x, y)] = self.shown[(x, y)].clone();
            }
        }
        self.shown = grown;
    }

    fn keep(&mut self, x: u16, y: u16, cell: &Cell) {
        let covered = x
            .saturating_add(cell.cell_width())
            .min(self.shown.area.right());
        self.shown[(x, y)] = cell.clone();
        for hidden in x.saturating_add(1)..covered {
            self.shown[(hidden, y)] = Cell::EMPTY;
        }
    }

    fn send(&mut self, run: Run) -> io::Result<()> {
        if run.steps.is_empty() {
            return Ok(());
        }
        let shown = &self.shown;
        self.inner.draw(
            run.steps
                .iter()
                .map(|&(lead, y, x)| (lead, y, &shown[(x, y)])),
        )
    }
}

impl<W: Write> Write for RowBackend<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.inner.write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        Write::flush(&mut self.inner)
    }
}

impl<W: Write> Backend for RowBackend<W> {
    type Error = io::Error;

    fn draw<'a, I>(&mut self, content: I) -> io::Result<()>
    where
        I: Iterator<Item = (u16, u16, &'a Cell)>,
    {
        let content: Vec<(u16, u16, &Cell)> = content.collect();
        let width = content.iter().map(|c| c.0.saturating_add(1)).max();
        let height = content.iter().map(|c| c.1.saturating_add(1)).max();
        if let (Some(width), Some(height)) = (width, height) {
            self.cover(width, height);
        }
        let mut rows: BTreeMap<u16, (bool, Vec<u16>)> = BTreeMap::new();
        for &(x, y, _) in &content {
            rows.entry(y)
                .or_insert_with(|| (row_in_doubt(&self.shown, y), Vec::new()))
                .1
                .push(x);
        }
        for (x, y, cell) in content {
            self.keep(x, y, cell);
        }
        let mut run = Run::default();
        for (y, (was_in_doubt, xs)) in rows {
            if !was_in_doubt && !row_in_doubt(&self.shown, y) {
                for x in xs {
                    run.print(&self.shown, x, y);
                }
                continue;
            }
            let last = xs.iter().copied().max().unwrap_or(0);
            let end = row_end(&self.shown, y).map_or(last, |e| e.max(last));
            for x in 0..=end {
                run.print(&self.shown, x, y);
            }
            let full = self.reaches_right_edge(&run);
            self.send(std::mem::take(&mut run))?;
            if !full {
                self.inner.write_all(ERASE_REST.as_bytes())?;
            }
        }
        self.send(run)
    }

    fn hide_cursor(&mut self) -> io::Result<()> {
        self.inner.hide_cursor()
    }

    fn show_cursor(&mut self) -> io::Result<()> {
        self.inner.show_cursor()
    }

    fn get_cursor_position(&mut self) -> io::Result<Position> {
        self.inner.get_cursor_position()
    }

    fn set_cursor_position<P: Into<Position>>(&mut self, position: P) -> io::Result<()> {
        self.inner.set_cursor_position(position)
    }

    fn clear(&mut self) -> io::Result<()> {
        self.forget();
        self.inner.clear()
    }

    fn clear_region(&mut self, clear_type: ClearType) -> io::Result<()> {
        if clear_type == ClearType::All {
            self.forget();
        }
        self.inner.clear_region(clear_type)
    }

    fn append_lines(&mut self, n: u16) -> io::Result<()> {
        self.forget();
        self.inner.append_lines(n)
    }

    fn size(&self) -> io::Result<Size> {
        let size = match self.fixed {
            Some(size) => size,
            None => self.inner.size()?,
        };
        self.width.set(Some(size.width));
        Ok(size)
    }

    fn window_size(&mut self) -> io::Result<WindowSize> {
        self.inner.window_size()
    }

    fn flush(&mut self) -> io::Result<()> {
        Backend::flush(&mut self.inner)
    }
}
