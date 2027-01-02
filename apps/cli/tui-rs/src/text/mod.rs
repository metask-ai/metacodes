#[allow(dead_code, clippy::all)]
pub mod line_utils;
pub mod markdown;
pub mod rows;
#[allow(dead_code, clippy::all)]
pub mod wrapping;

use unicode_segmentation::UnicodeSegmentation;

pub fn truncate_to_width(text: &str, max: usize) -> &str {
    let mut used = 0;
    for (i, cluster) in text.grapheme_indices(true) {
        let w = rows::cells(cluster);
        if used + w > max {
            return &text[..i];
        }
        used += w;
    }
    text
}
