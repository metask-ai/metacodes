use ratatui::style::Modifier;
use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::text::Span;
use unicode_width::UnicodeWidthChar;
use unicode_width::UnicodeWidthStr;

use super::theme;

pub const INDENT: &str = "  ";
pub const POINTER: &str = "❯";
pub const RULE: &str = "▔";

pub struct Row {
    pub number: Option<usize>,
    pub selected: bool,
    pub label: String,
    pub mark: Option<(Style, String)>,
    pub detail: String,
}

impl Row {
    fn label_width(&self) -> usize {
        let mark = self.mark.as_ref().map_or(0, |(_, m)| m.width() + 1);
        self.label.width() + mark
    }
}

pub struct Columns {
    pub number: usize,
    pub label: usize,
    pub detail: usize,
}

impl Columns {
    pub fn of(rows: &[Row]) -> Self {
        Self {
            number: rows
                .iter()
                .filter_map(|r| r.number.map(|n| n.to_string().len()))
                .max()
                .unwrap_or(0),
            label: rows.iter().map(Row::label_width).max().unwrap_or(0),
            detail: rows.iter().map(|r| r.detail.width()).max().unwrap_or(0),
        }
    }
}

pub struct Pane {
    pub cols: usize,
    pub width: usize,
    pub lines: Vec<Line<'static>>,
    pub linked: bool,
}

pub const COPY_HINT: &str = "Ctrl+Y copies the address";
pub const UNSHOWN_ADDRESS: &str = "(the address has characters that cannot be shown)";

impl Pane {
    pub fn new(cols: usize) -> Self {
        Self {
            cols: cols.max(20),
            width: cols.max(1),
            lines: Vec::new(),
            linked: false,
        }
    }

    pub fn rule(&mut self) {
        self.lines
            .push(Line::styled(RULE.repeat(self.cols), theme::dim()));
    }

    pub fn blank(&mut self) {
        self.lines.push(Line::raw(""));
    }

    pub fn line(&mut self, style: Style, value: &str) {
        let room = self.cols.saturating_sub(INDENT.len() + 1);
        let (shown, _) = clipped(value, room);
        self.lines.push(Line::from(vec![
            Span::raw(INDENT),
            Span::styled(shown, style),
        ]));
    }

    pub fn title(&mut self, value: &str) {
        self.line(Style::default().add_modifier(Modifier::BOLD), value);
    }

    pub fn text(&mut self, value: &str) {
        self.line(Style::default(), value);
    }

    pub fn dim(&mut self, value: &str) {
        self.line(theme::dim(), value);
    }

    pub fn paragraph(&mut self, style: Style, value: &str) {
        let width = self.cols.saturating_sub(INDENT.len() + 1);
        let mut rest = value.trim_matches(' ');
        while !rest.is_empty() {
            let word_end = rest.find(' ').unwrap_or(rest.len());
            if rest[..word_end].width() > width {
                self.lines.push(Line::raw(rest[..word_end].to_string()));
                rest = rest[word_end..].trim_start_matches(' ');
                continue;
            }
            let cut = wrap_point(rest, width);
            self.line(style, rest[..cut].trim_end_matches(' '));
            rest = rest[cut..].trim_start_matches(' ');
        }
    }

    pub fn spans(&mut self, parts: &[(Style, &str)]) {
        let mut room = self.cols.saturating_sub(INDENT.len() + 1);
        let mut out = vec![Span::raw(INDENT)];
        for (style, text) in parts {
            if room == 0 {
                break;
            }
            let (shown, used) = clipped(text, room);
            room = room.saturating_sub(used);
            out.push(Span::styled(shown, *style));
        }
        self.lines.push(Line::from(out));
    }

    pub fn url(&mut self, value: &str) {
        if !super::hyperlink::web_address(value) {
            self.paragraph(theme::warn(), UNSHOWN_ADDRESS);
            return;
        }
        self.linked = true;
        let link = Style::default().underline_color(super::hyperlink::scoped_marker(value));
        let mut piece = String::new();
        let mut used = 0;
        for c in value.chars() {
            let w = c.width().unwrap_or(0);
            if used + w > self.width && !piece.is_empty() {
                self.lines
                    .push(Line::from(Span::styled(std::mem::take(&mut piece), link)));
                used = 0;
            }
            piece.push(c);
            used += w;
        }
        self.lines.push(Line::from(Span::styled(piece, link)));
    }

    pub fn raw(&mut self, value: &str) {
        self.lines.push(Line::raw(value.to_string()));
    }

    pub fn footer(&mut self, hint: &str) {
        let hint = if self.linked {
            format!("{COPY_HINT} · {hint}")
        } else {
            hint.to_string()
        };
        self.line(theme::dim().add_modifier(Modifier::ITALIC), &hint);
    }

    pub fn linked_text(&mut self, style: Style, line: &str) {
        let Some(at) = line.find("https://").or_else(|| line.find("http://")) else {
            self.paragraph(style, line);
            return;
        };
        let end = line[at..]
            .find(char::is_whitespace)
            .map_or(line.len(), |n| at + n);
        let address = line[at..end].trim_end_matches(['.', ',', ';', ':', ')', ']']);
        let after = &line[at + address.len()..];
        let before = line[..at].trim_end();
        if !before.is_empty() {
            self.paragraph(style, before);
        }
        self.url(address);
        let after = after
            .trim_start_matches(['.', ',', ';', ':', ')', ']'])
            .trim();
        if !after.is_empty() {
            self.linked_text(style, after);
        }
    }

    pub fn option(&mut self, number: Option<usize>, selected: bool, label: &str, detail: &str) {
        let mut out = vec![Span::raw(INDENT)];
        let mut used = INDENT.len();
        let style = if selected {
            theme::accent()
        } else {
            Style::default()
        };
        out.push(Span::styled(
            if selected {
                format!("{POINTER} ")
            } else {
                "  ".to_string()
            },
            style,
        ));
        used += 2;
        if let Some(n) = number {
            let num = format!("{n}. ");
            used += num.len();
            out.push(Span::styled(num, style));
        }
        let (shown, w) = clipped(label, self.cols.saturating_sub(used + 1));
        used += w;
        out.push(Span::styled(shown, style));
        if !detail.is_empty() && used + 4 < self.cols {
            used += 3;
            let (shown, _) = clipped(detail, self.cols.saturating_sub(used + 1));
            out.push(Span::styled(format!(" · {shown}"), theme::dim()));
        }
        self.lines.push(Line::from(out));
    }

    pub fn row(&mut self, row: &Row, columns: &Columns) {
        let style = if row.selected {
            theme::accent()
        } else {
            Style::default()
        };
        let pointer = if row.selected {
            format!("{POINTER} ")
        } else {
            "  ".to_string()
        };
        let number = if columns.number > 0 {
            match row.number {
                Some(n) => format!("{:>width$}. ", n, width = columns.number),
                None => " ".repeat(columns.number + 2),
            }
        } else {
            String::new()
        };
        let fixed = INDENT.len() + 2 + number.len();
        let room = self.cols.saturating_sub(fixed + 1);
        let detail_room = if columns.detail > 0 {
            columns.detail + 2
        } else {
            0
        };
        let label_room = room.saturating_sub(detail_room).min(columns.label).max(1);
        let mark = row.mark.as_ref().map(|(mark_style, mark)| {
            let spare = label_room.saturating_sub(row.label.width() + 1);
            let (shown, width) = clipped(mark, spare.max(label_room * 2 / 3).max(1));
            (*mark_style, shown, width + 1)
        });
        let marked = mark.as_ref().map_or(0, |(_, _, width)| *width);
        let (label, mut used) = clipped(&row.label, label_room.saturating_sub(marked));
        let mut out = vec![Span::raw(INDENT), Span::styled(pointer, style)];
        if !number.is_empty() {
            out.push(Span::styled(number, style));
        }
        out.push(Span::styled(label, style));
        if let Some((mark_style, mark, width)) = mark {
            out.push(Span::raw(" "));
            out.push(Span::styled(mark, mark_style));
            used += width;
        }
        if columns.detail > 0 && fixed + label_room + detail_room < self.cols {
            let gap = label_room.saturating_sub(used)
                + 2
                + columns.detail.saturating_sub(row.detail.width());
            out.push(Span::raw(" ".repeat(gap)));
            out.push(Span::styled(row.detail.clone(), theme::dim()));
        }
        self.lines.push(Line::from(out));
    }

    pub fn search(&mut self, query: &str, placeholder: &str) {
        let prefix = INDENT.len() + 2;
        let room = self.cols.saturating_sub(prefix + 1);
        let mut out = vec![Span::raw(INDENT), Span::styled("⌕ ", theme::dim())];
        if query.is_empty() {
            out.push(Span::styled(clipped(placeholder, room).0, theme::dim()));
        } else {
            out.push(Span::raw(clipped(query, room).0));
        }
        self.lines.push(Line::from(out));
    }
}

pub fn clipped(value: &str, max_w: usize) -> (String, usize) {
    let width = value.width();
    if width <= max_w {
        return (value.to_string(), width);
    }
    if max_w == 0 {
        return (String::new(), 0);
    }
    let cut = wrap_point(value, max_w - 1);
    let head = &value[..cut];
    (format!("{head}…"), head.width() + 1)
}

pub fn wrap_point(s: &str, max_w: usize) -> usize {
    let mut w = 0;
    let mut last_space: Option<usize> = None;
    for (i, ch) in s.char_indices() {
        let cw = ch.width().unwrap_or(0);
        if w + cw > max_w {
            if ch == ' ' && i > 0 {
                return i;
            }
            if let Some(sp) = last_space
                && sp > 0
            {
                return sp + 1;
            }
            return if i == 0 { ch.len_utf8() } else { i };
        }
        if ch == ' ' {
            last_space = Some(i);
        }
        w += cw;
    }
    s.len()
}
