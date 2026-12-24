use std::collections::HashMap;

use ratatui::style::Style;
use ratatui::text::Line;
use unicode_width::UnicodeWidthStr;

use super::pane::Columns;
use super::pane::Pane;
use super::pane::Row;
use super::pane::clipped;
use super::theme;
use crate::app::sessions::EMPTY;
use crate::app::sessions::NO_MATCH;
use crate::app::sessions::Picker;
use crate::app::sessions::SourceTab;
use crate::app::sessions::format_size;
use crate::app::sessions::list_rows;
use crate::app::sessions::shown;
use crate::app::sessions::title;
use crate::app::share_text;
use crate::kernel::share::Probed;

pub const TITLE: &str = "Resume a session";
pub const HINT: &str =
    "↑/↓ select · enter resume · tab source · ctrl+s sort · ctrl+r rename · esc close";
pub const EMPTY_HINT: &str = "tab source · ctrl+s sort · esc close";
pub const RENAME_HINT: &str = "enter save · esc cancel · empty resets title";
const MODEL_MAX: usize = 24;

pub fn lines(
    picker: &Picker,
    marks: &HashMap<String, Option<Probed>>,
    cols: u16,
    rows: u16,
) -> Vec<Line<'static>> {
    let mut d = picker.clone();
    let visible = list_rows(rows as usize);
    d.scroll_into_view(visible);
    let mut p = Pane::new(cols as usize);
    p.rule();
    p.title(TITLE);
    let mut tabs: Vec<(Style, String)> = Vec::new();
    for (idx, tab) in [SourceTab::All, SourceTab::Metacodes, SourceTab::Metawork]
        .into_iter()
        .enumerate()
    {
        if idx > 0 {
            tabs.push((theme::dim(), "  ".to_string()));
        }
        if tab == d.source {
            tabs.push((theme::accent(), format!("[{}]", tab.label())));
        } else {
            tabs.push((theme::dim(), tab.label().to_string()));
        }
    }
    tabs.push((theme::dim(), format!("   sort: {}", d.sort.label())));
    let tab_refs: Vec<(Style, &str)> = tabs.iter().map(|(s, t)| (*s, t.as_str())).collect();
    p.spans(&tab_refs);
    p.search(&d.query, "Type to filter sessions...");

    if let Some(draft) = &d.renaming {
        p.spans(&[
            (theme::accent(), "Rename: "),
            (Style::default(), &draft.input),
        ]);
        if let Some(hint) = &draft.hint {
            p.line(theme::warn(), hint);
        } else {
            p.dim(RENAME_HINT);
        }
    } else if let Some(notice) = &d.notice {
        p.line(theme::warn(), notice);
    } else {
        let total = d.sessions.len();
        if total == 0 {
            p.dim(EMPTY_HINT);
        } else if !d.query.is_empty() {
            p.dim(&format!(
                "{total} match{} — keep typing, press enter, or Ctrl+R to rename",
                if total == 1 { "" } else { "es" }
            ));
        } else {
            p.dim(&format!(
                "{total} session{} · {HINT}",
                if total == 1 { "" } else { "s" }
            ));
        }
    }

    p.blank();
    let total = d.sessions.len();
    if total == 0 {
        if !d.query.is_empty() || d.source != SourceTab::All {
            p.text(NO_MATCH);
        } else {
            p.text(EMPTY);
        }
        return p.lines;
    }

    struct RowMeta {
        index: usize,
        age: String,
        source: String,
        count: String,
        model: String,
    }

    let window: Vec<RowMeta> = d
        .sessions
        .iter()
        .enumerate()
        .skip(d.top)
        .take(visible)
        .map(|(i, e)| {
            let size = format_size(e.byte_size);
            let count = if size.is_empty() {
                format!("{} msgs", e.message_count)
            } else {
                format!("{} msgs · {size}", e.message_count)
            };
            RowMeta {
                index: i,
                age: d.age(e),
                source: e.shown_source(),
                count,
                model: clipped(&shown(&e.model), MODEL_MAX).0,
            }
        })
        .collect();
    let age_w = window.iter().map(|m| m.age.width()).max().unwrap_or(0);
    let source_w = window.iter().map(|m| m.source.width()).max().unwrap_or(0);
    let count_w = window.iter().map(|m| m.count.width()).max().unwrap_or(0);
    let model_w = window.iter().map(|m| m.model.width()).max().unwrap_or(0);
    let shown_rows: Vec<Row> = window
        .into_iter()
        .map(|m| {
            let entry = &d.sessions[m.index];
            let mut label = title(entry);
            if entry.is_read_only_future() {
                label.push_str(&format!(" [v{} read-only]", entry.format_version));
            }
            let mark = marks
                .get(&entry.session_id)
                .and_then(Option::as_ref)
                .and_then(share_text::row_mark)
                .map(|(busy, text)| {
                    let style = if busy { theme::accent() } else { theme::dim() };
                    (style, text)
                });
            let mut detail = format!(
                "{} · {} · {}",
                padded(&m.age, age_w),
                padded(&m.source, source_w),
                padded(&m.count, count_w),
            );
            if model_w > 0 {
                detail.push_str(&format!(" · {}", padded(&m.model, model_w)));
            }
            Row {
                number: None,
                selected: m.index == d.sel,
                label,
                mark,
                detail,
            }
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
