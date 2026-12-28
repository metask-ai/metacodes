use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::text::Span;
use unicode_width::UnicodeWidthStr;

use super::theme;
use crate::app::UiState;
use crate::app::dialog::AskDialog;
use crate::app::dialog::Dialog;
use crate::app::dialog::MAX_FOLDED_ARG_LINES;
use crate::app::dialog::PermissionDialog;
use crate::app::dialog::answer_rows;
use crate::app::dialog::content_width;
use crate::text::rows::cells;
use crate::text::rows::wrap_rows;
use crate::text::truncate_to_width;

pub const PERMISSION_TITLE: &str = "Permission required";
pub const OTHER_LABEL: &str = "Type something";
pub const CHAT_LABEL: &str = "Chat about this";
const MAX_DESC_PREVIEW: usize = 72;
const PREVIEW_MAXLINES: usize = 6;
const NARROWEST_OPTIONS: usize = 34;
const PREVIEW_EDGES: usize = 4;
const ROOMY_PREVIEW: usize = 24;
const MORE_MARKS: usize = 2;

pub fn lines(state: &UiState, width: u16) -> Vec<Line<'static>> {
    lines_and_cursor(state, width).0
}

pub fn lines_and_cursor(state: &UiState, width: u16) -> (Vec<Line<'static>>, Option<(u16, u16)>) {
    match &state.dialog {
        Some(Dialog::Permission(d)) => (permission_lines(d, width, state.height), None),
        Some(Dialog::Ask(d)) => ask_lines_and_cursor(d, width, state.height, state.theme.unicode()),
        None => (Vec::new(), None),
    }
}

fn line_word(n: usize) -> &'static str {
    if n == 1 { "line" } else { "lines" }
}

pub fn permission_lines(d: &PermissionDialog, cols: u16, rows: u16) -> Vec<Line<'static>> {
    let width = content_width(cols);
    let page = d.page(cols, rows);
    if page.too_small {
        let hint = if d.expanded {
            "Resize to read arguments"
        } else {
            "Resize or tab to read"
        };
        return vec![Line::raw(hint)];
    }
    let arg_lines = d.arg_lines(cols);
    let shown = &arg_lines[page.first..page.first + page.count];
    let total = page.total;
    let mut content: Vec<Vec<Span<'static>>> = Vec::new();
    if !page.arguments_only {
        content.push(vec![Span::styled(
            crate::app::dialog::permission_tool_label(&d.request.tool),
            theme::bold(),
        )]);
        for row in d.reason_rows(width) {
            content.push(vec![Span::styled(row, theme::dim())]);
        }
        let location_style = match &d.location {
            Some(location) if location.outside => theme::warn(),
            _ => theme::dim(),
        };
        for row in d.location_rows(width) {
            content.push(vec![Span::styled(row, location_style)]);
        }
    }
    for line in shown {
        content.push(vec![Span::styled(line.clone(), theme::dim())]);
    }
    let hidden = total - shown.len();
    if hidden > 0 || d.expanded {
        let hint = if page.arguments_only {
            if cols >= 19 {
                "←/→ page · tab back".to_string()
            } else {
                "←/→ Tab".to_string()
            }
        } else if d.expanded && hidden > 0 {
            format!(
                "{}–{}/{} · ←/→ page · tab to show less",
                page.first + usize::from(!shown.is_empty()),
                page.first + shown.len(),
                total
            )
        } else if !d.expanded && shown.len() < total.min(MAX_FOLDED_ARG_LINES) {
            format!("… {hidden} more {} · tab to read", line_word(hidden))
        } else if !d.expanded {
            format!("tab to show all {total} {}", line_word(total))
        } else {
            "tab to show less".to_string()
        };
        content.push(vec![Span::styled(hint, theme::dim())]);
    }
    if page.arguments_only {
        return content.into_iter().map(Line::from).collect();
    }
    content.push(Vec::new());
    for (i, opt) in d.options.iter().enumerate() {
        let label = d.label(opt.choice);
        let selected = i == d.selected;
        for (r, row) in answer_rows(&label, width).into_iter().enumerate() {
            let text = if r == 0 {
                let arrow = if selected { "→ " } else { "  " };
                format!("{arrow}[{}] {row}", opt.key)
            } else {
                format!("      {row}")
            };
            if selected {
                content.push(vec![Span::styled(text, theme::accent())]);
            } else {
                content.push(vec![Span::raw(text)]);
            }
        }
    }
    draw_box(PERMISSION_TITLE, content)
}

fn span_width(spans: &[Span<'_>]) -> usize {
    spans.iter().map(|s| s.content.width()).sum()
}

fn draw_box(title: &str, content: Vec<Vec<Span<'static>>>) -> Vec<Line<'static>> {
    let padding = 1;
    let title_w = title.width();
    let max_w = content
        .iter()
        .map(|l| span_width(l))
        .max()
        .unwrap_or(0)
        .max(title_w + 4);
    let inner_w = max_w + padding * 2;
    let dim = theme::dim();
    let mut out = Vec::new();
    let used = title_w + 3;
    out.push(Line::from(vec![
        Span::styled("╭─ ".to_string(), dim),
        Span::styled(title.to_string(), theme::accent()),
        Span::styled(
            format!(" {}╮", "─".repeat(inner_w.saturating_sub(used))),
            dim,
        ),
    ]));
    for spans in content {
        let pad = (inner_w - padding).saturating_sub(span_width(&spans));
        let mut row = vec![Span::styled("│".to_string(), dim), Span::raw(" ")];
        row.extend(spans);
        row.push(Span::raw(" ".repeat(pad)));
        row.push(Span::styled("│".to_string(), dim));
        out.push(Line::from(row));
    }
    out.push(Line::styled(format!("╰{}╯", "─".repeat(inner_w)), dim));
    out
}

fn dialog_width(cols: u16) -> usize {
    let cols = cols as usize;
    if (20..=200).contains(&cols) { cols } else { 80 }
}

pub fn nav_bar(d: &AskDialog, width: usize, unicode: bool) -> Line<'static> {
    let dim = theme::dim();
    let accent = theme::accent();
    let on_submit = d.on_submit();
    let mut est = 2 + 2 + 7 + 4;
    for q in &d.questions {
        est += 3 + q.header.width().min(12) + 2;
    }
    let chip = |answered: bool| match (unicode, answered) {
        (true, true) => "☒",
        (true, false) => "☐",
        (false, true) => "[x]",
        (false, false) => "[ ]",
    };
    let left = if unicode { "←" } else { "<" };
    let mut spans = vec![Span::styled(left.to_string(), dim), Span::raw("  ")];
    if est > width {
        if !on_submit {
            let header = truncate_with_ellipsis(&d.questions[d.view].header, 12);
            spans.push(Span::styled(
                format!("{} {header}", chip(d.states[d.view].answered)),
                accent,
            ));
        }
        spans.push(Span::styled(
            format!(
                "  ({}/{})  ",
                (d.view + 1).min(d.questions.len()),
                d.questions.len()
            ),
            dim,
        ));
    } else {
        for (i, q) in d.questions.iter().enumerate() {
            let style = if i == d.view { accent } else { dim };
            let header = truncate_with_ellipsis(&q.header, 12);
            spans.push(Span::styled(
                format!("{} {header}", chip(d.states[i].answered)),
                style,
            ));
            spans.push(Span::raw("  "));
        }
    }
    spans.push(Span::styled(
        if unicode { "✔ Submit" } else { "v Submit" }.to_string(),
        if on_submit { accent } else { dim },
    ));
    spans.push(Span::raw("  "));
    spans.push(Span::styled(
        if unicode { "→" } else { ">" }.to_string(),
        dim,
    ));
    Line::from(spans)
}

fn submit_lines(d: &AskDialog, width: usize, unicode: bool) -> Vec<Line<'static>> {
    let dim = theme::dim();
    let accent = theme::accent();
    let mut out = vec![nav_bar(d, width, unicode), Line::raw("Review your answers")];
    if !d.all_answered() {
        out.push(Line::styled(
            "⚠ You have not answered all questions".to_string(),
            theme::warn(),
        ));
    }
    out.push(Line::raw("Ready to submit your answers?"));
    for (i, label) in ["Submit answers", "Cancel"].iter().enumerate() {
        if i == d.submit_sel {
            let pointer = if unicode { "❯" } else { ">" };
            out.push(Line::styled(
                format!("{pointer} {}. {label}", i + 1),
                accent,
            ));
        } else {
            out.push(Line::raw(format!("  {}. {label}", i + 1)));
        }
    }
    out.push(Line::styled("─".repeat(width), dim));
    out.push(Line::styled(
        "Enter to select · ↑/↓ to navigate · Esc to cancel".to_string(),
        dim,
    ));
    out
}

fn line_width(line: &Line<'_>) -> usize {
    line.spans.iter().map(|s| s.content.width()).sum()
}

fn note_rows(lead: Span<'static>, note: &str, room: usize) -> Vec<Line<'static>> {
    let indent = lead.width();
    wrap_rows(note, room.saturating_sub(indent).max(1))
        .into_iter()
        .enumerate()
        .map(|(i, row)| {
            let lead = if i == 0 {
                lead.clone()
            } else {
                Span::raw(" ".repeat(indent))
            };
            Line::from(vec![lead, Span::raw(row)])
        })
        .collect()
}

fn preview_box(
    d: &AskDialog,
    preview: &str,
    inner: usize,
) -> (Vec<Line<'static>>, Option<(usize, usize)>) {
    let dim = theme::dim();
    let st = d.state();
    let note = st.notes.get(st.selected).cloned().unwrap_or_default();
    let mut out = vec![Line::styled(format!("┌{}┐", "─".repeat(inner + 2)), dim)];
    let all: Vec<&str> = preview.split('\n').collect();
    for text in all.iter().take(PREVIEW_MAXLINES) {
        let shown = truncate_with_ellipsis(text, inner);
        let pad = inner.saturating_sub(shown.width());
        out.push(Line::from(vec![
            Span::styled("│".to_string(), dim),
            Span::raw(format!(" {shown}{} ", " ".repeat(pad))),
            Span::styled("│".to_string(), dim),
        ]));
    }
    if all.len() > PREVIEW_MAXLINES {
        let head = format!("├── ✂ ── {} lines hidden ", all.len() - PREVIEW_MAXLINES);
        let fill = (inner + 3).saturating_sub(head.width());
        out.push(Line::styled(format!("{head}{}┤", "─".repeat(fill)), dim));
    }
    out.push(Line::styled(format!("└{}┘", "─".repeat(inner + 2)), dim));
    let mut cursor = None;
    if st.editing_note {
        if note.is_empty() {
            cursor = Some((out.len(), 2));
            out.push(Line::from(vec![
                Span::raw("  "),
                Span::styled("Add notes on this design…".to_string(), dim),
            ]));
        } else {
            let rows = note_rows(Span::raw("  "), &note, inner + PREVIEW_EDGES);
            if let Some(last) = rows.last() {
                cursor = Some((out.len() + rows.len() - 1, line_width(last)));
            }
            out.extend(rows);
        }
    }
    if !note.is_empty() && !st.editing_note {
        out.extend(note_rows(
            Span::styled("Notes: ", dim),
            &note,
            inner + PREVIEW_EDGES,
        ));
    } else if !st.editing_note {
        out.push(Line::styled("Notes: press n to add notes".to_string(), dim));
    }
    (out, cursor)
}

fn beside(
    left: Vec<Line<'static>>,
    right: Vec<Line<'static>>,
    left_col: usize,
    left_cursor: Option<(usize, usize)>,
    right_cursor: Option<(usize, usize)>,
) -> (Vec<Line<'static>>, Option<(usize, usize)>) {
    let rows = left.len().max(right.len());
    let mut out = Vec::new();
    let mut cursor = None;
    let mut left = left.into_iter();
    let mut right = right.into_iter();
    for row in 0..rows {
        let mut spans: Vec<Span<'static>> = Vec::new();
        let l = left.next();
        let w = l.as_ref().map(line_width).unwrap_or(0);
        if let Some(l) = l {
            spans.extend(l.spans);
        }
        if let Some((_, cx)) = left_cursor.filter(|(cy, _)| *cy == row) {
            cursor = Some((row, cx));
        }
        if let Some(r) = right.next() {
            let pad = if left_col > w { left_col - w } else { 1 };
            if let Some((_, cx)) = right_cursor.filter(|(cy, _)| *cy == row) {
                cursor = Some((row, w + pad + cx));
            }
            spans.push(Span::raw(" ".repeat(pad)));
            spans.extend(r.spans);
        }
        out.push(Line::from(spans));
    }
    (out, cursor)
}

struct AskParts {
    head: Vec<Line<'static>>,
    question: Vec<Line<'static>>,
    options: Vec<Vec<Line<'static>>>,
    selected: usize,
    selected_tail: bool,
    other_cursor: Option<(usize, usize)>,
    preview: Vec<Line<'static>>,
    preview_tail: bool,
    preview_cursor: Option<(usize, usize)>,
    left_col: usize,
    foot: Vec<Line<'static>>,
}

fn row_count(blocks: &[Vec<Line<'static>>]) -> usize {
    blocks.iter().map(Vec::len).sum()
}

fn kept_rows(
    mut rows: Vec<Line<'static>>,
    room: usize,
    tail: bool,
    cursor: Option<(usize, usize)>,
) -> (Vec<Line<'static>>, Option<(usize, usize)>) {
    if tail {
        let dropped = rows.len().saturating_sub(room);
        let kept = rows.split_off(dropped);
        let cursor = cursor.and_then(|(cy, cx)| (cy >= dropped).then_some((cy - dropped, cx)));
        (kept, cursor)
    } else {
        rows.truncate(room);
        let cursor = cursor.filter(|(cy, _)| *cy < room);
        (rows, cursor)
    }
}

fn options_window(
    options: Vec<Vec<Line<'static>>>,
    selected: usize,
    selected_tail: bool,
    other_cursor: Option<(usize, usize)>,
    room: usize,
) -> (Vec<Line<'static>>, Option<(usize, usize)>) {
    let total = options.len();
    let marks = |start: usize, end: usize| usize::from(start > 0) + usize::from(end < total);
    let fits =
        |start: usize, end: usize| row_count(&options[start..end]) + marks(start, end) <= room;
    let start = (0..selected)
        .find(|&start| fits(start, selected + 1))
        .unwrap_or(selected);
    let end = (selected + 2..=total)
        .take_while(|&end| fits(start, end))
        .last()
        .unwrap_or(selected + 1);
    let marked = room > marks(start, end);
    let block_room = if marked {
        room - marks(start, end)
    } else {
        room
    };
    let before_selected = row_count(&options[start..selected]);
    let rel_cursor = other_cursor.map(|(cy, cx)| (before_selected + cy, cx));
    let more = |arrow: &str, n: usize| Line::styled(format!("  {arrow} {n} more"), theme::dim());
    let mut out = Vec::new();
    if marked && start > 0 {
        out.push(more("↑", start));
    }
    let shown: Vec<Line<'static>> = options
        .into_iter()
        .take(end)
        .skip(start)
        .flatten()
        .collect();
    let (kept, cursor) = kept_rows(shown, block_room, selected_tail, rel_cursor);
    let cursor = cursor.map(|(cy, cx)| (out.len() + cy, cx));
    out.extend(kept);
    if marked && end < total {
        out.push(more("↓", total - end));
    }
    (out, cursor)
}

impl AskParts {
    fn with_preview(
        &self,
        options: Vec<Line<'static>>,
        options_cursor: Option<(usize, usize)>,
        room: usize,
    ) -> (Vec<Line<'static>>, Option<(usize, usize)>) {
        if self.preview.is_empty() {
            return (options, options_cursor);
        }
        let (preview, preview_cursor) = kept_rows(
            self.preview.clone(),
            room,
            self.preview_tail,
            self.preview_cursor,
        );
        beside(
            options,
            preview,
            self.left_col,
            options_cursor,
            preview_cursor,
        )
    }

    fn within(mut self, width: usize, limit: usize) -> (Vec<Line<'static>>, Option<(u16, u16)>) {
        let options = row_count(&self.options).max(self.preview.len());
        let mut out = std::mem::take(&mut self.head);
        let mut question = std::mem::take(&mut self.question);
        let mut foot = std::mem::take(&mut self.foot);
        let max_x = width.saturating_sub(1);
        let to_pos = |base_y: usize, c: Option<(usize, usize)>| {
            c.map(|(cy, cx)| (cx.min(max_x) as u16, (base_y + cy) as u16))
        };
        if out.len() + question.len() + 1 + options + foot.len() <= limit {
            out.extend(question);
            out.push(Line::default());
            let base_y = out.len();
            let before_selected = row_count(&self.options[..self.selected]);
            let options_cursor = self.other_cursor.map(|(cy, cx)| (before_selected + cy, cx));
            let shown = std::mem::take(&mut self.options)
                .into_iter()
                .flatten()
                .collect();
            let (body, cursor) = self.with_preview(shown, options_cursor, options);
            out.extend(body);
            out.extend(foot);
            return (out, to_pos(base_y, cursor));
        }
        if foot.len() >= limit {
            foot.remove(0);
        }
        let mut room = limit.saturating_sub(foot.len());
        let picked = options
            .min(self.options[self.selected].len() + MORE_MARKS)
            .min((room - room / 3).max(1 + MORE_MARKS));
        let spaced = room > out.len() + 1 + picked;
        if spaced {
            room -= out.len() + 1;
        } else {
            out.clear();
        }
        let question_room = room.saturating_sub(picked.max(options.min(room / 3)));
        if question.len() > question_room {
            question.truncate(question_room);
            if let Some(last) = question.last_mut() {
                let kept =
                    truncate_to_width(&last.to_string(), width.saturating_sub(1)).to_string();
                *last = Line::styled(format!("{kept}…"), theme::accent());
            }
        }
        let options_room = room - question.len();
        out.extend(question);
        if spaced {
            out.push(Line::default());
        }
        let base_y = out.len();
        let (shown, options_cursor) = options_window(
            std::mem::take(&mut self.options),
            self.selected,
            self.selected_tail,
            self.other_cursor,
            options_room,
        );
        let (body, cursor) = self.with_preview(shown, options_cursor, options_room);
        out.extend(body);
        out.extend(foot);
        (out, to_pos(base_y, cursor))
    }
}

fn option_blocks(
    d: &AskDialog,
    width: usize,
    unicode: bool,
) -> (Vec<Vec<Line<'static>>>, Option<(usize, usize)>) {
    let q = d.question();
    let st = d.state();
    let real = q.options.len();
    let mut other_cursor = None;
    let blocks = (0..real + 2)
        .map(|idx| {
            let selected = idx == st.selected;
            let mut lead = match (selected, unicode) {
                (false, _) => "  ",
                (true, true) => "❯ ",
                (true, false) => "> ",
            }
            .to_string();
            lead.push_str(&format!("{}. ", idx + 1));
            if q.multi && idx < real + 1 {
                let on = if idx < real {
                    st.checked[idx]
                } else {
                    !st.other.is_empty()
                };
                lead.push_str(match (on, unicode) {
                    (false, _) => "[ ] ",
                    (true, true) => "[✔] ",
                    (true, false) => "[x] ",
                });
            }
            let mut text = if idx == real + 1 {
                CHAT_LABEL
            } else if idx < real {
                q.options[idx].label.as_str()
            } else if st.other.is_empty() {
                OTHER_LABEL
            } else {
                st.other.as_str()
            }
            .to_string();
            let marker = if unicode { '▏' } else { '_' };
            if idx == real && selected {
                text.push(marker);
            }
            let style = if selected {
                theme::accent()
            } else {
                Style::default()
            };
            let indent = cells(&lead);
            let mut rows: Vec<Line<'static>> =
                wrap_rows(&text, width.saturating_sub(indent).max(1))
                    .into_iter()
                    .enumerate()
                    .map(|(i, row)| {
                        let lead = if i == 0 {
                            lead.clone()
                        } else {
                            " ".repeat(indent)
                        };
                        Line::styled(format!("{lead}{row}"), style)
                    })
                    .collect();
            if idx == real && selected {
                if st.other.is_empty() {
                    other_cursor = Some((0, indent));
                } else if let Some(last) = rows.last() {
                    let x = line_width(last).saturating_sub(1);
                    other_cursor = Some((rows.len() - 1, x));
                }
            }
            if idx < real && !q.options[idx].description.is_empty() {
                let indent = if q.multi { 2 } else { 5 };
                let shown = truncate_with_ellipsis(&q.options[idx].description, MAX_DESC_PREVIEW);
                rows.extend(
                    wrap_rows(&shown, width.saturating_sub(indent).max(1))
                        .into_iter()
                        .map(|row| {
                            Line::from(vec![
                                Span::raw(" ".repeat(indent)),
                                Span::styled(row, theme::dim()),
                            ])
                        }),
                );
            }
            rows
        })
        .collect();
    (blocks, other_cursor)
}

pub fn ask_lines(d: &AskDialog, cols: u16, rows: u16, unicode: bool) -> Vec<Line<'static>> {
    ask_lines_and_cursor(d, cols, rows, unicode).0
}

pub fn ask_lines_and_cursor(
    d: &AskDialog,
    cols: u16,
    rows: u16,
    unicode: bool,
) -> (Vec<Line<'static>>, Option<(u16, u16)>) {
    let width = dialog_width(cols);
    if d.on_submit() {
        return (submit_lines(d, width, unicode), None);
    }
    let text_width = (cols as usize).max(1);
    let dim = theme::dim();
    let q = d.question();
    let st = d.state();
    let head = if d.multi_question() {
        vec![nav_bar(d, width, unicode)]
    } else {
        vec![
            Line::from(vec![
                Span::raw(" "),
                Span::styled(
                    format!(
                        "{} {}",
                        if unicode { "☐" } else { "[ ]" },
                        truncate_with_ellipsis(&q.header, 12)
                    ),
                    dim,
                ),
            ]),
            Line::styled(format!("╰{}╯", "─".repeat(width.saturating_sub(2))), dim),
        ]
    };
    let question = wrap_rows(&q.question, text_width)
        .into_iter()
        .map(|row| Line::styled(row, theme::accent()))
        .collect();
    let has_preview = d.has_preview();
    let (mut options, mut other_cursor) = option_blocks(d, text_width, unicode);
    let mut preview = Vec::new();
    let mut preview_cursor = None;
    let mut left_col = 0;
    if has_preview {
        let widest = option_blocks(d, usize::MAX, unicode)
            .0
            .iter()
            .flatten()
            .map(line_width)
            .max()
            .unwrap_or(0);
        let roomy = width.saturating_sub(PREVIEW_EDGES + ROOMY_PREVIEW);
        left_col = (widest + 2).min(roomy).max(NARROWEST_OPTIONS);
        (options, other_cursor) = option_blocks(d, text_width.min(left_col - 2), unicode);
        let inner = if width > left_col + 6 {
            width - left_col - PREVIEW_EDGES
        } else {
            40
        };
        (preview, preview_cursor) = preview_box(d, &q.options[st.selected].preview, inner);
    }
    let hint = if has_preview && st.editing_note {
        "ctrl+g to edit in $EDITOR · Esc to cancel"
    } else if d.on_other() {
        "Type your answer · Enter to submit · Esc to cancel"
    } else if has_preview {
        "Enter to select · ↑/↓ to navigate · n to add notes · Esc to cancel"
    } else {
        "Enter to select · ↑/↓ to navigate · Esc to cancel"
    };
    let mut foot = vec![Line::styled("─".repeat(width), dim)];
    foot.extend(
        wrap_rows(hint, text_width)
            .into_iter()
            .map(|row| Line::styled(row, dim)),
    );
    let active_other_cursor = if has_preview && st.editing_note {
        None
    } else {
        other_cursor
    };
    let parts = AskParts {
        head,
        question,
        options,
        selected: st.selected,
        selected_tail: d.on_other(),
        other_cursor: active_other_cursor,
        preview,
        preview_tail: st.editing_note,
        preview_cursor,
        left_col,
        foot,
    };
    parts.within(text_width, (rows as usize).saturating_sub(1).max(1))
}

fn truncate_with_ellipsis(text: &str, max: usize) -> String {
    if text.width() <= max {
        return text.to_string();
    }
    format!("{}…", truncate_to_width(text, max.saturating_sub(1)))
}
