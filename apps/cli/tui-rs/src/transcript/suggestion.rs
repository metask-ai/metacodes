use ratatui::text::Span;
use unicode_width::UnicodeWidthStr;

use super::cell::Logical;
use super::cell::Wrap;
use crate::path_style::PathStyle;
use crate::text::truncate_to_width;
use crate::view::theme;

const LEAD: &str = "  suggestion: explain or improve ";

fn row(file: &str, cols: usize) -> Option<String> {
    let room = cols.saturating_sub(1 + LEAD.width());
    if file.width() <= room {
        return Some(format!("{LEAD}{file}"));
    }
    if room < 2 {
        return None;
    }
    let (opening, name) = match file.strip_prefix('"') {
        Some(quoted) => ("\"", file_name(quoted)),
        None => ("", file_name(file)),
    };
    let room = room - opening.len();
    if name.width() <= room {
        return Some(format!("{LEAD}{opening}{name}"));
    }
    let kept = truncate_to_width(name, room - 1);
    let kept = if opening.is_empty() {
        kept
    } else {
        &kept[..whole_escapes(name, kept.len())]
    };
    if kept.is_empty() {
        return None;
    }
    Some(format!("{LEAD}{opening}{kept}…"))
}

fn file_name(path: &str) -> &str {
    PathStyle::new(false).file_name(path)
}

fn whole_escapes(quoted: &str, end: usize) -> usize {
    let bytes = quoted.as_bytes();
    let mut at = 0;
    while at < end {
        let unit = match (bytes[at], bytes.get(at + 1)) {
            (b'\\', Some(b'0'..=b'7')) => 4,
            (b'\\', _) => 2,
            _ => 1,
        };
        if unit > end - at {
            break;
        }
        at += unit;
    }
    at
}

pub(super) fn lines(file: &str, width: u16) -> Vec<Logical> {
    row(file, width as usize)
        .map(|text| {
            Logical::spans(
                "",
                "",
                theme::dim(),
                vec![Span::styled(text, theme::dim())],
                Wrap::None,
            )
        })
        .into_iter()
        .collect()
}
