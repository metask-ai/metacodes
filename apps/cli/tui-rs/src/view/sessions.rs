use ratatui::text::Line;
use unicode_width::UnicodeWidthStr;

use super::pane::Columns;
use super::pane::Pane;
use super::pane::Row;
use super::pane::clipped;
use crate::app::sessions::EMPTY;
use crate::app::sessions::Picker;
use crate::app::sessions::list_rows;
use crate::app::sessions::shown;
use crate::app::sessions::title;

pub const TITLE: &str = "Resume a session";
pub const HINT: &str = "↑/↓ to select · enter to resume · esc to close";
pub const EMPTY_HINT: &str = "esc to close";
const MODEL_MAX: usize = 32;

pub fn lines(picker: &Picker, cols: u16, rows: u16) -> Vec<Line<'static>> {
    let mut d = picker.clone();
    let visible = list_rows(rows as usize);
    d.scroll_into_view(visible);
    let mut p = Pane::new(cols as usize);
    p.rule();
    p.title(TITLE);
    let total = d.sessions.len();
    if total == 0 {
        p.dim(EMPTY_HINT);
        p.blank();
        p.text(EMPTY);
        return p.lines;
    }
    p.dim(&format!(
        "{total} session{} · {HINT}",
        if total == 1 { "" } else { "s" }
    ));
    p.blank();
    let window: Vec<(usize, String, String)> = d
        .sessions
        .iter()
        .enumerate()
        .skip(d.top)
        .take(visible)
        .map(|(i, e)| (i, d.age(e), clipped(&shown(&e.model), MODEL_MAX).0))
        .collect();
    let age_w = window.iter().map(|(_, a, _)| a.width()).max().unwrap_or(0);
    let model_w = window.iter().map(|(_, _, m)| m.width()).max().unwrap_or(0);
    let shown_rows: Vec<Row> = window
        .into_iter()
        .map(|(i, age, model)| Row {
            number: i + 1,
            selected: i == d.sel,
            label: title(&d.sessions[i]),
            detail: format!("{} · {}", padded(&age, age_w), padded(&model, model_w)),
        })
        .collect();
    let columns = Columns::of(&shown_rows);
    for row in &shown_rows {
        p.row(row, &columns);
    }
    if d.top + visible < total {
        p.dim(&format!("  ↓ {} more", total - d.top - visible));
    }
    p.lines
}

fn padded(text: &str, width: usize) -> String {
    format!("{text}{}", " ".repeat(width.saturating_sub(text.width())))
}
