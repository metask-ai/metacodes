use std::collections::HashMap;

use ratatui::style::Style;
use ratatui::text::Line;
use unicode_width::UnicodeWidthStr;

use super::pane::Columns;
use super::pane::INDENT;
use super::pane::Pane;
use super::pane::Row;
use super::pane::clipped;
use super::readonly::wrapped;
use super::search_bar;
use super::theme;
use crate::app::load_failure::NEXT_STEP;
use crate::app::load_failure::Start;
use crate::app::sessions::Picker;
use crate::app::sessions::SourceTab;
use crate::app::sessions::folder_display_label;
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
const FOLDER_MAX: usize = 32;
pub const START_HINT: &str =
    "↑/↓ select · enter resume · esc new session · tab source · ctrl+s sort · ctrl+r rename";
pub const LIST_AGAIN: &str = "Press enter to try again, or esc to start a new session.";
pub const EMPTY_START_HINT: &str = "esc new session · tab source · ctrl+s sort";

fn told(p: &mut Pane, style: Style, value: &str) {
    let room = p.cols.saturating_sub(INDENT.len() + 1);
    for line in wrapped(value, room) {
        p.line(style, &line);
    }
}

fn failure_lines(start: &Start, cols: u16) -> Vec<Line<'static>> {
    let Some(failure) = start.failure() else {
        return Vec::new();
    };
    let mut p = Pane::new(cols as usize);
    told(&mut p, theme::warn(), &failure.text);
    told(&mut p, theme::dim(), NEXT_STEP);
    p.lines
}

pub fn failure_rows(start: &Start, cols: u16) -> usize {
    failure_lines(start, cols).len()
}

pub fn lines(
    picker: &Picker,
    marks: &HashMap<String, Option<Probed>>,
    cols: u16,
    rows: u16,
) -> Vec<Line<'static>> {
    lines_for(picker, marks, &Start::Settled, cols, rows)
}

pub fn lines_for(
    picker: &Picker,
    marks: &HashMap<String, Option<Probed>>,
    start: &Start,
    cols: u16,
    rows: u16,
) -> Vec<Line<'static>> {
    lines_for_mode(picker, marks, start, cols, rows, true)
}

pub fn lines_for_mode(
    picker: &Picker,
    marks: &HashMap<String, Option<Probed>>,
    start: &Start,
    cols: u16,
    rows: u16,
    unicode: bool,
) -> Vec<Line<'static>> {
    render(picker, marks, start, cols, rows, unicode).0
}

pub fn cursor_pos_for(
    picker: &Picker,
    marks: &HashMap<String, Option<Probed>>,
    start: &Start,
    cols: u16,
    rows: u16,
    unicode: bool,
) -> Option<(u16, u16)> {
    render(picker, marks, start, cols, rows, unicode).1
}

fn render(
    picker: &Picker,
    marks: &HashMap<String, Option<Probed>>,
    start: &Start,
    cols: u16,
    rows: u16,
    unicode: bool,
) -> (Vec<Line<'static>>, Option<(u16, u16)>) {
    let mut d = picker.clone();
    let failure = failure_lines(start, cols);
    let visible = list_rows((rows as usize).saturating_sub(failure.len()));
    d.scroll_into_view(visible);
    let (hint, empty_hint) = if start.choosing() {
        (
            crate::l10n::resume_start_hint(),
            crate::l10n::resume_empty_start_hint(),
        )
    } else {
        (crate::l10n::resume_hint(), crate::l10n::resume_empty_hint())
    };
    let mut p = Pane::new(cols as usize);
    p.rule();
    p.title(crate::l10n::resume_title());
    p.lines.extend(failure);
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
    tabs.push((
        theme::dim(),
        crate::l10n::resume_sort_label(&d.sort.label()),
    ));
    let tab_refs: Vec<(Style, &str)> = tabs.iter().map(|(s, t)| (*s, t.as_str())).collect();
    p.spans(&tab_refs);
    let (search_lines, mut cursor) = search_bar::render(&d.query, p.lines.len(), p.cols, unicode);
    p.lines.extend(search_lines);

    if let Some(draft) = &d.renaming {
        let rename_y = p.lines.len();
        let rename_prefix = crate::l10n::resume_rename_label();
        let prefix_w = INDENT.len() + rename_prefix.width();
        let room = p.cols.saturating_sub(prefix_w + 2);
        let shown = search_bar::tail_clip(&draft.input, room, unicode);
        p.spans(&[(theme::accent(), rename_prefix), (Style::default(), &shown)]);
        cursor = search_bar::input_cursor(prefix_w, &shown, rename_y, p.cols);
        if let Some(hint) = &draft.hint {
            p.line(theme::warn(), hint);
        } else {
            p.dim(crate::l10n::resume_rename_hint());
        }
    } else if let Some(confirm) = &d.confirm_folder {
        p.line(
            theme::accent(),
            &crate::l10n::resume_confirm_folder(&confirm.folder_label),
        );
        p.dim(crate::l10n::resume_confirm_folder_hint());
    } else if let Some(notice) = &d.notice {
        p.line(theme::warn(), notice);
    } else {
        let total = d.sessions.len();
        if total == 0 {
            p.dim(empty_hint);
        } else if !d.query.is_empty() {
            p.dim(&crate::l10n::resume_matches(total as u64));
        } else {
            p.dim(&crate::l10n::resume_sessions(total as u64, &hint));
        }
    }

    p.blank();
    let total = d.sessions.len();
    if let Some(unlisted) = &d.unlisted {
        told(&mut p, theme::warn(), unlisted);
        told(&mut p, theme::dim(), crate::l10n::resume_list_again());
        return (p.lines, cursor);
    }
    if total == 0 {
        if !d.query.is_empty() || d.source != SourceTab::All {
            p.text(crate::l10n::resume_no_match());
        } else {
            p.text(crate::l10n::resume_empty());
        }
        return (p.lines, cursor);
    }

    struct RowMeta {
        index: usize,
        age: String,
        source: String,
        count: String,
        model: String,
        folder: String,
    }

    let has_other_folder = d
        .sessions
        .iter()
        .skip(d.top)
        .take(visible)
        .any(|e| !e.in_current_folder);
    let folder_max = if cols <= 84 { 18 } else { FOLDER_MAX };
    let model_max = if has_other_folder && cols <= 96 {
        14
    } else {
        MODEL_MAX
    };

    let window: Vec<RowMeta> = d
        .sessions
        .iter()
        .enumerate()
        .skip(d.top)
        .take(visible)
        .map(|(i, e)| {
            let size = format_size(e.byte_size);
            let count = if size.is_empty() {
                crate::l10n::resume_msgs(&e.message_count)
            } else {
                crate::l10n::resume_msgs_size(&e.message_count, &size)
            };
            let folder = if e.in_current_folder {
                String::new()
            } else {
                search_bar::tail_clip(&folder_display_label(e), folder_max, unicode)
            };
            RowMeta {
                index: i,
                age: d.age(e),
                source: e.shown_source(),
                count,
                model: clipped(&shown(&e.model), model_max).0,
                folder,
            }
        })
        .collect();
    let age_w = window.iter().map(|m| m.age.width()).max().unwrap_or(0);
    let source_w = window.iter().map(|m| m.source.width()).max().unwrap_or(0);
    let count_w = window.iter().map(|m| m.count.width()).max().unwrap_or(0);
    let model_w = window.iter().map(|m| m.model.width()).max().unwrap_or(0);
    let folder_w = window.iter().map(|m| m.folder.width()).max().unwrap_or(0);
    let shown_rows: Vec<Row> = window
        .into_iter()
        .map(|m| {
            let entry = &d.sessions[m.index];
            let mut label = title(entry);
            if entry.is_read_only_future() {
                label.push_str(&crate::l10n::resume_read_only_future(&entry.format_version));
            }
            if entry.diverged {
                label.push_str(crate::l10n::resume_diverged());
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
            if folder_w > 0 {
                if m.folder.is_empty() {
                    detail.push_str(&" ".repeat(3 + folder_w));
                } else {
                    detail.push_str(&format!(" · {}", padded(&m.folder, folder_w)));
                }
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
        p.dim(&crate::l10n::resume_more(&(total - d.top - visible)));
    }
    (p.lines, cursor)
}

pub(super) fn padded(text: &str, width: usize) -> String {
    format!("{text}{}", " ".repeat(width.saturating_sub(text.width())))
}
