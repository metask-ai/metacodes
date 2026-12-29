use ratatui::text::Line;
use ratatui::text::Span;
use unicode_width::UnicodeWidthChar;
use unicode_width::UnicodeWidthStr;

use super::theme;

pub const PREFIX: &str = "Search: ";
pub const UNDERLINE: usize = 24;

pub fn tail_clip(text: &str, max_width: usize, unicode: bool) -> String {
    if text.width() <= max_width {
        return text.to_string();
    }
    if max_width == 0 {
        return String::new();
    }
    let prefix = if unicode {
        "…"
    } else if max_width >= 4 {
        "..."
    } else {
        "."
    };
    let budget = max_width.saturating_sub(prefix.width());
    let mut tail: Vec<char> = Vec::new();
    let mut w = 0;
    for c in text.chars().rev() {
        let cw = c.width().unwrap_or(0);
        if w + cw > budget {
            break;
        }
        w += cw;
        tail.push(c);
    }
    while matches!(tail.last(), Some(c) if c.width().unwrap_or(0) == 0) {
        tail.pop();
    }
    let kept: String = tail.into_iter().rev().collect();
    format!("{prefix}{kept}")
}

pub fn render(
    query: &str,
    row_y: usize,
    cols: usize,
    unicode: bool,
) -> (Vec<Line<'static>>, Option<(u16, u16)>) {
    let limit = cols.saturating_sub(1);
    let prefix = crate::l10n::picker_search();
    let prefix_w = 2 + prefix.width();
    let after_prefix = limit.saturating_sub(prefix_w);
    let mut spans = vec![Span::raw("  "), Span::raw(prefix.to_string())];
    let cursor_x = if query.is_empty() {
        prefix_w
    } else {
        let text_room = after_prefix.saturating_sub(1);
        let shown = tail_clip(query, text_room, unicode);
        let u = prefix_w + shown.width();
        spans.push(Span::raw(shown));
        u
    };
    let cursor = (cursor_x < limit).then_some((cursor_x as u16, row_y as u16));
    let underline = Line::from(vec![
        Span::raw(" ".repeat(prefix_w.min(limit))),
        Span::styled(
            (if unicode { "─" } else { "-" }).repeat(UNDERLINE.min(after_prefix)),
            theme::dim(),
        ),
    ]);
    (vec![Line::from(spans), underline], cursor)
}

pub fn input_cursor(prefix_w: usize, text: &str, row_y: usize, cols: usize) -> Option<(u16, u16)> {
    let limit = cols.saturating_sub(1);
    let x = prefix_w + text.width();
    (x < limit).then_some((x as u16, row_y as u16))
}
