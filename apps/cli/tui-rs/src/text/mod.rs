#[allow(dead_code, clippy::all)]
pub mod line_utils;
pub mod markdown;
#[allow(dead_code, clippy::all)]
pub mod wrapping;

use unicode_width::UnicodeWidthChar;

pub fn truncate_to_width(text: &str, max: usize) -> &str {
    let mut used = 0;
    for (i, ch) in text.char_indices() {
        let w = ch.width().unwrap_or(0);
        if used + w > max {
            return &text[..i];
        }
        used += w;
    }
    text
}
