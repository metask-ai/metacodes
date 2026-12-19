#[allow(dead_code, clippy::all)]
pub mod line_utils;
pub mod markdown;
#[allow(dead_code, clippy::all)]
pub mod wrapping;

use unicode_width::UnicodeWidthChar;
use unicode_width::UnicodeWidthStr;

pub const ENTER_SIGN: char = '⏎';

pub const ENTER_SIGN_IS_WIDE: bool = cfg!(windows);

pub fn truncate_to_width(text: &str, max: usize) -> &str {
    truncate_to_columns_with(text, max, false)
}

pub fn columns(text: &str) -> usize {
    columns_with(text, ENTER_SIGN_IS_WIDE)
}

pub fn columns_with(text: &str, wide_enter: bool) -> usize {
    let wide = if wide_enter {
        text.matches(ENTER_SIGN).count()
    } else {
        0
    };
    text.width() + wide
}

pub fn truncate_to_columns(text: &str, max: usize) -> &str {
    truncate_to_columns_with(text, max, ENTER_SIGN_IS_WIDE)
}

pub fn truncate_to_columns_with(text: &str, max: usize, wide_enter: bool) -> &str {
    let mut used = 0;
    for (i, ch) in text.char_indices() {
        let w = if wide_enter && ch == ENTER_SIGN {
            2
        } else {
            ch.width().unwrap_or(0)
        };
        if used + w > max {
            return &text[..i];
        }
        used += w;
    }
    text
}
