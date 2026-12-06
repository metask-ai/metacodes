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
use crate::text::truncate_to_width;

pub const PERMISSION_TITLE: &str = "Permission required";
pub const OTHER_LABEL: &str = "Type something";
pub const CHAT_LABEL: &str = "Chat about this";
const WIDEST_CONTENT: usize = 64;
const NARROWEST_CONTENT: usize = 20;
const BOX_EDGES: usize = 4;
const MAX_DESC_PREVIEW: usize = 72;

pub fn lines(state: &UiState, width: u16) -> Vec<Line<'static>> {
    match &state.dialog {
        Some(Dialog::Permission(d)) => permission_lines(d, width),
        Some(Dialog::Ask(d)) => ask_lines(d, width),
        None => Vec::new(),
    }
}

fn wrap_hard(text: &str, width: usize) -> Vec<String> {
    let mut out = Vec::new();
    for logical in text.split('\n') {
        let mut current = String::new();
        let mut used = 0;
        for ch in logical.chars() {
            let w = unicode_width::UnicodeWidthChar::width(ch).unwrap_or(0);
            if used + w > width && used > 0 {
                out.push(std::mem::take(&mut current));
                used = 0;
            }
            current.push(ch);
            used += w;
        }
        out.push(current);
    }
    out
}

fn line_word(n: usize) -> &'static str {
    if n == 1 { "line" } else { "lines" }
}

pub fn permission_lines(d: &PermissionDialog, cols: u16) -> Vec<Line<'static>> {
    let width = (cols as usize)
        .saturating_sub(BOX_EDGES)
        .clamp(NARROWEST_CONTENT, WIDEST_CONTENT);
    let tool = d.request.tool.name.clone();
    let arg_lines = if d.request.arguments_json.is_empty() {
        Vec::new()
    } else {
        wrap_hard(&d.request.arguments_json, width)
    };
    let total = arg_lines.len();
    let shown = if d.expanded {
        total
    } else {
        total.min(MAX_FOLDED_ARG_LINES)
    };
    let mut content: Vec<Vec<Span<'static>>> = vec![vec![Span::styled(tool, theme::bold())]];
    for line in &arg_lines[..shown] {
        content.push(vec![Span::styled(line.clone(), theme::dim())]);
    }
    let hidden = total - shown;
    if hidden > 0 || d.expanded {
        let hint = if d.expanded {
            "tab to show less".to_string()
        } else if shown < total.min(MAX_FOLDED_ARG_LINES) {
            format!("… {hidden} more {} · tab to read", line_word(hidden))
        } else {
            format!("tab to show all {total} {}", line_word(total))
        };
        content.push(vec![Span::styled(hint, theme::dim())]);
    }
    content.push(Vec::new());
    for (i, opt) in d.options.iter().enumerate() {
        let label = d.label(opt.choice);
        let text = format!("[{}] {}", opt.key, label);
        let room = width.saturating_sub(2);
        let text = truncate_to_width(&text, room).to_string();
        if i == d.selected {
            content.push(vec![Span::styled(format!("→ {text}"), theme::accent())]);
        } else {
            content.push(vec![Span::raw(format!("  {text}"))]);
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

pub fn ask_lines(d: &AskDialog, cols: u16) -> Vec<Line<'static>> {
    let cols = cols as usize;
    let width = if (20..=200).contains(&cols) { cols } else { 80 };
    let sep_w = width;
    let dim = theme::dim();
    let accent = theme::accent();
    let q = d.question();
    let mut out: Vec<Line<'static>> = Vec::new();
    if d.questions.len() > 1 {
        let mut spans = vec![Span::styled("←".to_string(), dim), Span::raw("  ")];
        for (i, question) in d.questions.iter().enumerate() {
            let style = if i == d.current { accent } else { dim };
            let chip = if d.answers[i].is_some() { "☒" } else { "☐" };
            let header = truncate_with_ellipsis(&question.header, 12);
            spans.push(Span::styled(format!("{chip} {header}"), style));
            spans.push(Span::raw("  "));
        }
        spans.push(Span::styled("✔ Submit".to_string(), dim));
        spans.push(Span::raw("  "));
        spans.push(Span::styled("→".to_string(), dim));
        out.push(Line::from(spans));
    } else {
        out.push(Line::from(vec![
            Span::raw(" "),
            Span::styled(format!("☐ {}", truncate_with_ellipsis(&q.header, 12)), dim),
        ]));
        out.push(Line::styled(
            format!("╰{}╯", "─".repeat(sep_w.saturating_sub(2))),
            dim,
        ));
    }
    out.push(Line::styled(q.question.clone(), accent));
    out.push(Line::default());
    let real = q.options.len();
    for idx in 0..real + 2 {
        let selected = idx == d.selected;
        let mut text = String::new();
        text.push_str(if selected { "❯ " } else { "  " });
        text.push_str(&format!("{}. ", idx + 1));
        if q.multi && idx < real + 1 {
            let on = idx < real && d.checked[d.current][idx];
            text.push_str(if on { "[✔] " } else { "[ ] " });
        }
        if idx == real {
            let other = &d.other_text[d.current];
            text.push_str(if other.is_empty() { OTHER_LABEL } else { other });
            if selected {
                text.push('▏');
            }
        } else if idx == real + 1 {
            text.push_str(CHAT_LABEL);
        } else {
            text.push_str(&q.options[idx].label);
        }
        let style = if selected { accent } else { Style::default() };
        out.push(Line::styled(text, style));
        if idx < real && !q.options[idx].description.is_empty() {
            let indent = if q.multi { 2 } else { 5 };
            let desc = truncate_with_ellipsis(&q.options[idx].description, MAX_DESC_PREVIEW);
            out.push(Line::from(vec![
                Span::raw(" ".repeat(indent)),
                Span::styled(desc, dim),
            ]));
        }
    }
    out.push(Line::styled("─".repeat(sep_w), dim));
    let hint = if d.on_other() {
        "Type your answer · Enter to submit · Esc to cancel"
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
