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
use crate::text::truncate_to_width;

pub const PERMISSION_TITLE: &str = "Permission required";
pub const OTHER_LABEL: &str = "Type something";
pub const CHAT_LABEL: &str = "Chat about this";
const MAX_DESC_PREVIEW: usize = 72;
const PREVIEW_MAXLINES: usize = 6;

pub fn lines(state: &UiState, width: u16) -> Vec<Line<'static>> {
    match &state.dialog {
        Some(Dialog::Permission(d)) => permission_lines(d, width, state.height),
        Some(Dialog::Ask(d)) => ask_lines(d, width, state.theme.unicode()),
        None => Vec::new(),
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

fn preview_box(d: &AskDialog, preview: &str, inner: usize) -> Vec<Line<'static>> {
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
    if st.editing_note {
        if note.is_empty() {
            out.push(Line::from(vec![
                Span::raw("  "),
                Span::styled("Add notes on this design…".to_string(), dim),
            ]));
        } else {
            out.push(Line::raw(format!("  {note}")));
        }
    }
    if !note.is_empty() && !st.editing_note {
        out.push(Line::from(vec![
            Span::styled("Notes: ".to_string(), dim),
            Span::raw(note),
        ]));
    } else if !st.editing_note {
        out.push(Line::styled("Notes: press n to add notes".to_string(), dim));
    }
    out
}

fn beside(
    left: Vec<Line<'static>>,
    right: Vec<Line<'static>>,
    left_col: usize,
) -> Vec<Line<'static>> {
    let rows = left.len().max(right.len());
    let mut out = Vec::new();
    let mut left = left.into_iter();
    let mut right = right.into_iter();
    for _ in 0..rows {
        let mut spans: Vec<Span<'static>> = Vec::new();
        let l = left.next();
        let w = l.as_ref().map(line_width).unwrap_or(0);
        if let Some(l) = l {
            spans.extend(l.spans);
        }
        if let Some(r) = right.next() {
            let pad = if left_col > w { left_col - w } else { 1 };
            spans.push(Span::raw(" ".repeat(pad)));
            spans.extend(r.spans);
        }
        out.push(Line::from(spans));
    }
    out
}

pub fn ask_lines(d: &AskDialog, cols: u16, unicode: bool) -> Vec<Line<'static>> {
    let width = dialog_width(cols);
    if d.on_submit() {
        return submit_lines(d, width, unicode);
    }
    let sep_w = width;
    let dim = theme::dim();
    let accent = theme::accent();
    let q = d.question();
    let st = d.state();
    let mut out: Vec<Line<'static>> = Vec::new();
    if d.multi_question() {
        out.push(nav_bar(d, width, unicode));
    } else {
        out.push(Line::from(vec![
            Span::raw(" "),
            Span::styled(
                format!(
                    "{} {}",
                    if unicode { "☐" } else { "[ ]" },
                    truncate_with_ellipsis(&q.header, 12)
                ),
                dim,
            ),
        ]));
        out.push(Line::styled(
            format!("╰{}╯", "─".repeat(sep_w.saturating_sub(2))),
            dim,
        ));
    }
    out.push(Line::styled(q.question.clone(), accent));
    out.push(Line::default());
    let real = q.options.len();
    let mut options: Vec<Line<'static>> = Vec::new();
    for idx in 0..real + 2 {
        let selected = idx == st.selected;
        let mut text = String::new();
        text.push_str(match (selected, unicode) {
            (false, _) => "  ",
            (true, true) => "❯ ",
            (true, false) => "> ",
        });
        text.push_str(&format!("{}. ", idx + 1));
        if q.multi && idx < real + 1 {
            let on = if idx < real {
                st.checked[idx]
            } else {
                !st.other.is_empty()
            };
            text.push_str(match (on, unicode) {
                (false, _) => "[ ] ",
                (true, true) => "[✔] ",
                (true, false) => "[x] ",
            });
        }
        if idx == real {
            text.push_str(if st.other.is_empty() {
                OTHER_LABEL
            } else {
                &st.other
            });
            if selected {
                text.push(if unicode { '▏' } else { '_' });
            }
        } else if idx == real + 1 {
            text.push_str(CHAT_LABEL);
        } else {
            text.push_str(&q.options[idx].label);
        }
        let style = if selected { accent } else { Style::default() };
        options.push(Line::styled(text, style));
        if idx < real && !q.options[idx].description.is_empty() {
            let indent = if q.multi { 2 } else { 5 };
            let desc = truncate_with_ellipsis(&q.options[idx].description, MAX_DESC_PREVIEW);
            options.push(Line::from(vec![
                Span::raw(" ".repeat(indent)),
                Span::styled(desc, dim),
            ]));
        }
    }
    let has_preview = d.has_preview();
    if has_preview {
        let max_left = options.iter().map(line_width).max().unwrap_or(0);
        let left_col = (max_left + 2).max(34);
        let inner = if width > left_col + 6 {
            width - left_col - 4
        } else {
            40
        };
        let right = preview_box(d, &q.options[st.selected].preview, inner);
        out.extend(beside(options, right, left_col));
    } else {
        out.extend(options);
    }
    out.push(Line::styled("─".repeat(sep_w), dim));
    let hint = if has_preview && st.editing_note {
        "ctrl+g to edit in $EDITOR · Esc to cancel"
    } else if d.on_other() {
        "Type your answer · Enter to submit · Esc to cancel"
    } else if has_preview {
        "Enter to select · ↑/↓ to navigate · n to add notes · Esc to cancel"
    } else {
        "Enter to select · ↑/↓ to navigate · Esc to cancel"
    };
    out.push(Line::styled(hint.to_string(), dim));
    out
}

fn truncate_with_ellipsis(text: &str, max: usize) -> String {
    if text.width() <= max {
        return text.to_string();
    }
    format!("{}…", truncate_to_width(text, max.saturating_sub(1)))
}
