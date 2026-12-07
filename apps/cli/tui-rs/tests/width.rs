use std::path::PathBuf;

use unicode_width::UnicodeWidthChar;

fn zig_ranges(src: &str, name: &str) -> Vec<(u32, u32)> {
    let start = src.find(&format!("pub const {name} = ")).expect("table");
    let body = &src[start..];
    let end = body.find("};").expect("table end");
    body[..end]
        .lines()
        .filter_map(|l| {
            let l = l.trim().strip_prefix(".{ ")?.strip_suffix(" },")?;
            let (a, b) = l.split_once(", ")?;
            let hex = |s: &str| u32::from_str_radix(s.trim_start_matches("0x"), 16).ok();
            Some((hex(a)?, hex(b)?))
        })
        .collect()
}

fn zig_width(cp: u32, zero: &[(u32, u32)], wide: &[(u32, u32)]) -> usize {
    if cp < 0xA0 {
        return if cp < 0x20 || cp == 0x7F { 0 } else { 1 };
    }
    let hit = |t: &[(u32, u32)]| t.iter().any(|&(a, b)| a <= cp && cp <= b);
    if hit(zero) {
        0
    } else if hit(wide) {
        2
    } else {
        1
    }
}

const SHARED_RANGES: [(u32, u32); 9] = [
    (0x20, 0x7E),
    (0x0300, 0x036F),
    (0x3041, 0x3096),
    (0x30A1, 0x30FA),
    (0x4E00, 0x9FFF),
    (0xAC00, 0xD7A3),
    (0xFF01, 0xFF60),
    (0x1F300, 0x1F5FF),
    (0x1F600, 0x1F64F),
];

#[test]
fn char_widths_match_the_zig_unicode_tables_for_common_scripts() {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../src/repl/tui/char_width.zig");
    let src = std::fs::read_to_string(&path).expect("zig table");
    assert!(src.contains("unicode_version = \"16.0.0\""));
    let zero = zig_ranges(&src, "zero");
    let wide = zig_ranges(&src, "wide");
    assert!(
        zero.len() > 100 && wide.len() > 50,
        "{} {}",
        zero.len(),
        wide.len()
    );
    let mut diffs = Vec::new();
    for &(lo, hi) in &SHARED_RANGES {
        for cp in lo..=hi {
            let Some(c) = char::from_u32(cp) else {
                continue;
            };
            let ours = c.width().unwrap_or(0);
            let theirs = zig_width(cp, &zero, &wide);
            if ours != theirs {
                diffs.push(format!("U+{cp:04X} rust={ours} zig={theirs}"));
            }
        }
    }
    assert!(diffs.is_empty(), "{diffs:#?}");
    for c in ['\u{0}', '\u{1b}', '\u{7f}'] {
        assert_eq!(c.width().unwrap_or(0), 0);
    }
}
