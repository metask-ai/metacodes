use std::ops::Range;

use ratatui::buffer::CellWidth;
use textwrap::WordSeparator;
use unicode_segmentation::UnicodeSegmentation;

pub fn cells(text: &str) -> usize {
    text.graphemes(true)
        .filter(|g| !g.contains(char::is_control))
        .map(|g| usize::from(g.cell_width()))
        .sum()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Joint {
    Narrow,
    Free,
    Held,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Cluster<'a> {
    pub at: usize,
    pub text: &'a str,
    pub width: usize,
    pub joint: Joint,
}

fn line_break_offsets(line: &str) -> Vec<usize> {
    if line.is_ascii() {
        return Vec::new();
    }
    WordSeparator::UnicodeBreakProperties
        .find_words(line)
        .scan(0, |end, word| {
            *end += word.word.len() + word.whitespace.len();
            Some(*end)
        })
        .collect()
}

pub fn clusters(line: &str) -> Vec<Cluster<'_>> {
    let offsets = line_break_offsets(line);
    let mut before = 0;
    line.grapheme_indices(true)
        .map(|(at, text)| {
            let width = cells(text);
            let joint = if at == 0 || before.max(width) < 2 {
                Joint::Narrow
            } else if offsets.binary_search(&at).is_ok() {
                Joint::Free
            } else {
                Joint::Held
            };
            before = width;
            Cluster {
                at,
                text,
                width,
                joint,
            }
        })
        .collect()
}

struct Word {
    clusters: Range<usize>,
    width: usize,
    gap: usize,
}

fn split_words(line: &[Cluster<'_>]) -> Vec<Word> {
    let mut words: Vec<Word> = Vec::new();
    let mut open = false;
    let mut gap = 0;
    for (i, cluster) in line.iter().enumerate() {
        if cluster.text == " " {
            open = false;
            gap += cluster.width;
            continue;
        }
        match words.last_mut() {
            Some(word) if open && cluster.joint != Joint::Free => {
                word.clusters.end = i + 1;
                word.width += cluster.width;
            }
            _ => {
                words.push(Word {
                    clusters: i..i + 1,
                    width: cluster.width,
                    gap,
                });
                gap = 0;
                open = true;
            }
        }
    }
    words
}

pub fn wrap_words(line: &str, first: usize, rest: usize) -> Vec<Range<usize>> {
    let line = clusters(line);
    let span = |r: Range<usize>| line[r.start].at..line[r.end - 1].at + line[r.end - 1].text.len();
    let mut rows: Vec<Range<usize>> = Vec::new();
    let mut row: Option<(Range<usize>, usize)> = None;
    for word in split_words(&line) {
        let limit = if rows.is_empty() { first } else { rest };
        if let Some((held, used)) = row.as_mut()
            && *used + word.gap + word.width <= limit
        {
            held.end = word.clusters.end;
            *used += word.gap + word.width;
            continue;
        }
        rows.extend(row.take().map(|(held, _)| span(held)));
        let mut start = word.clusters.start;
        let mut used = 0;
        let mut i = start;
        while i < word.clusters.end {
            let limit = if rows.is_empty() { first } else { rest };
            if used > 0 && used + line[i].width > limit {
                let cut = (start + 1..=i)
                    .rev()
                    .find(|&k| line[k].joint != Joint::Held)
                    .unwrap_or(i);
                rows.push(span(start..cut));
                used = line[cut..i].iter().map(|c| c.width).sum();
                start = cut;
                continue;
            }
            used += line[i].width;
            i += 1;
        }
        row = Some((start..word.clusters.end, used));
    }
    rows.extend(row.map(|(held, _)| span(held)));
    rows
}

pub fn wrap_rows(text: &str, width: usize) -> Vec<String> {
    let mut out = Vec::new();
    for logical in text.split('\n') {
        let rows = wrap_words(logical, width, width);
        if rows.is_empty() {
            out.push(String::new());
        }
        out.extend(rows.into_iter().map(|r| logical[r].to_string()));
    }
    out
}

pub fn wrap_point(text: &str, width: usize) -> usize {
    let mut used = 0;
    let mut last = None;
    let mut loose = None;
    for cluster in clusters(text) {
        let at = cluster.at;
        let space = cluster.text == " ";
        if used + cluster.width > width {
            return match cluster.joint {
                _ if at == 0 => cluster.text.len(),
                _ if space => at,
                Joint::Free => at,
                Joint::Narrow => last.unwrap_or(at),
                Joint::Held => last.or(loose).unwrap_or(at),
            };
        }
        if at > 0 {
            if space {
                last = Some(at + 1);
            } else if cluster.joint == Joint::Free {
                last = Some(at);
            }
            if cluster.joint != Joint::Held {
                loose = Some(at);
            }
        }
        used += cluster.width;
    }
    text.len()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn closing_punctuation_stays_with_the_text_before_it() {
        assert_eq!(wrap_rows("你好世界，今天", 8), ["你好世", "界，今天"]);
        assert_eq!(wrap_rows("你好（世界）吧", 6), ["你好", "（世", "界）吧"]);
        assert_eq!(wrap_rows("abcdefgh，好", 8), ["abcdefg", "h，好"]);
        assert_eq!(wrap_rows("好！！！！", 4), ["好！", "！！", "！"]);
    }

    #[test]
    fn english_wraps_at_spaces_only() {
        assert_eq!(
            wrap_rows("a path/to/file, then-some more", 12),
            ["a", "path/to/file", ", then-some", "more"]
        );
        assert_eq!(wrap_rows("one  two", 8), ["one  two"]);
        assert_eq!(wrap_rows("one\n\ntwo", 8), ["one", "", "two"]);
        assert_eq!(wrap_rows("", 8), [""]);
    }

    #[test]
    fn a_wrap_point_follows_the_same_rules() {
        assert_eq!(
            &"你好世界，今天"[..wrap_point("你好世界，今天", 8)],
            "你好世"
        );
        assert_eq!(&"abcdefgh，"[..wrap_point("abcdefgh，", 8)], "abcdefg");
        assert_eq!(
            &"fix the build"[..wrap_point("fix the build", 9)],
            "fix the "
        );
        assert_eq!(
            &"fix the build"[..wrap_point("fix the build", 7)],
            "fix the"
        );
        assert_eq!(&"abcdef"[..wrap_point("abcdef", 4)], "abcd");
        assert_eq!(&"你好"[..wrap_point("你好", 1)], "你");
    }
}
