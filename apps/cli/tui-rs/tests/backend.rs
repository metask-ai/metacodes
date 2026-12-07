mod common;

use std::io::Write;
use std::sync::Arc;
use std::sync::Mutex;

use common::moves_after_joined_emoji;
use metacodes_tui::term::backend::RowBackend;
use ratatui::Terminal;
use ratatui::backend::Backend;
use ratatui::layout::Rect;
use ratatui::style::Color;
use ratatui::style::Style;

const ROW: &str = "表情行：👨‍👩‍👧‍👦 家庭 · 🏳️‍🌈 彩虹旗 · 🇨🇳 国旗 · 👍🏽 肤色 · 🧑‍💻 程序员 · 结尾";

#[derive(Clone, Default)]
struct Sink(Arc<Mutex<Vec<u8>>>);

impl Write for Sink {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl Sink {
    fn take(&self) -> Vec<u8> {
        std::mem::take(&mut *self.0.lock().unwrap())
    }
}

fn terminal(sink: &Sink, width: u16, height: u16) -> Terminal<RowBackend<Sink>> {
    Terminal::with_options(
        RowBackend::new(sink.clone()),
        ratatui::TerminalOptions {
            viewport: ratatui::Viewport::Fixed(Rect::new(0, 0, width, height)),
        },
    )
    .unwrap()
}

fn paint(term: &mut Terminal<RowBackend<Sink>>, rows: &[(u16, u16, &str)]) {
    term.draw(|frame| {
        let buf = frame.buffer_mut();
        for &(x, y, text) in rows {
            buf.set_string(x, y, text, Style::default());
        }
    })
    .unwrap();
}

fn moves(raw: &[u8]) -> Vec<String> {
    let text = String::from_utf8_lossy(raw);
    let mut out = Vec::new();
    let mut rest = text.as_ref();
    while let Some(at) = rest.find("\x1b[") {
        let tail = &rest[at + 2..];
        let end = tail
            .find(|c: char| ('\x40'..='\x7e').contains(&c))
            .unwrap_or(tail.len());
        if tail[end..].starts_with('H') {
            out.push(tail[..end].to_string());
        }
        rest = &tail[end.min(tail.len())..];
    }
    out
}

fn printed(raw: &[u8]) -> String {
    let text = String::from_utf8_lossy(raw);
    let mut out = String::new();
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' {
            if chars.next() == Some('[') {
                for n in chars.by_ref() {
                    if ('\x40'..='\x7e').contains(&n) {
                        break;
                    }
                }
            }
            continue;
        }
        out.push(c);
    }
    out
}

#[test]
fn a_row_with_joined_emoji_goes_out_whole_from_its_first_column() {
    let sink = Sink::default();
    let mut term = terminal(&sink, 80, 3);
    paint(&mut term, &[(4, 1, ROW)]);
    let raw = sink.take();
    assert_eq!(moves(&raw).first().map(String::as_str), Some("2;1"));
    assert_eq!(moves(&raw).len(), 1, "{:?}", moves(&raw));
    let out = printed(&raw);
    assert!(out.starts_with(&format!("    {ROW}")), "{out:?}");
    let text = String::from_utf8_lossy(&raw);
    assert!(
        text.contains("结尾\x1b[39m\x1b[49m\x1b[59m\x1b[0m\x1b[K"),
        "{text:?}"
    );
    assert_eq!(moves_after_joined_emoji(&raw), Vec::<String>::new());
}

#[test]
fn a_change_after_a_joined_emoji_rewrites_the_row_without_a_move_inside_it() {
    let sink = Sink::default();
    let mut term = terminal(&sink, 80, 3);
    paint(&mut term, &[(0, 0, ROW), (0, 2, "tail")]);
    sink.take();
    let changed = ROW.replace("家庭", "亲人").replace("结尾", "完了");
    paint(&mut term, &[(0, 0, &changed), (0, 2, "tail")]);
    let raw = sink.take();
    assert_eq!(moves(&raw)[0], "1;1");
    assert_eq!(moves(&raw).len(), 1, "{:?}", moves(&raw));
    assert!(printed(&raw).starts_with(&changed), "{:?}", printed(&raw));
    assert_eq!(moves_after_joined_emoji(&raw), Vec::<String>::new());
}

#[test]
fn a_row_that_loses_its_emoji_is_rewritten_whole_and_its_tail_erased() {
    let sink = Sink::default();
    let mut term = terminal(&sink, 40, 3);
    paint(&mut term, &[(0, 1, "🇨🇳 国旗 · end")]);
    sink.take();
    paint(&mut term, &[(0, 1, "plain")]);
    let raw = sink.take();
    let text = String::from_utf8_lossy(&raw);
    assert!(text.starts_with("\x1b[2;1Hplain"), "{text:?}");
    assert!(text.contains("\x1b[K"), "{text:?}");
    assert_eq!(moves(&raw).len(), 1, "{:?}", moves(&raw));
}

#[test]
fn a_joined_emoji_last_in_its_row_is_followed_by_the_erase_before_any_move() {
    let sink = Sink::default();
    let mut term = terminal(&sink, 40, 4);
    paint(&mut term, &[(0, 0, "ab"), (0, 2, "row two")]);
    sink.take();
    paint(&mut term, &[(0, 0, "a🇨🇳"), (0, 2, "row 2")]);
    let raw = sink.take();
    assert_eq!(moves_after_joined_emoji(&raw), Vec::<String>::new());
    let text = String::from_utf8_lossy(&raw);
    assert!(
        text.contains("a🇨🇳\x1b[39m\x1b[49m\x1b[59m\x1b[0m\x1b[K\x1b[3;5H"),
        "{text:?}"
    );
}

#[test]
fn plain_and_cjk_rows_are_unchanged_by_the_run_writer() {
    let sink = Sink::default();
    let mut term = terminal(&sink, 40, 4);
    paint(&mut term, &[(0, 0, "中文 mixed 混排"), (2, 2, "plain")]);
    let raw = sink.take();
    let moves = moves(&raw);
    assert_eq!(moves.first().map(String::as_str), Some("1;1"));
    assert!(moves.contains(&"3;3".to_string()), "{moves:?}");
    assert!(
        !moves.contains(&"1;3".to_string()),
        "no move after 中: {moves:?}"
    );
    let out = printed(&raw);
    assert!(out.starts_with("中文mixed混排plain"), "{out:?}");
}

#[test]
fn a_gap_between_changes_after_a_plain_cell_is_still_a_move() {
    let sink = Sink::default();
    let mut term = terminal(&sink, 40, 2);
    paint(&mut term, &[(0, 0, "abcdefghij")]);
    sink.take();
    paint(&mut term, &[(0, 0, "Xbcdefghi家")]);
    let raw = sink.take();
    assert_eq!(moves(&raw)[..2], ["1;1".to_string(), "1;10".to_string()]);
    assert_eq!(printed(&raw), "X家");
}

#[test]
fn a_full_clear_forgets_what_was_shown() {
    use ratatui::backend::ClearType;
    use ratatui::buffer::Cell;
    let sink = Sink::default();
    let mut backend = RowBackend::new(sink.clone());
    let first: Vec<(u16, u16, Cell)> = [(0, "👍🏽"), (2, "h"), (3, "i")]
        .into_iter()
        .map(|(x, s)| (x, 0, Cell::new(s)))
        .collect();
    backend
        .draw(first.iter().map(|(x, y, c)| (*x, *y, c)))
        .unwrap();
    backend.clear_region(ClearType::All).unwrap();
    sink.take();
    let second = [(0u16, 0u16, Cell::new("👍🏽")), (6, 0, Cell::new("Z"))];
    backend
        .draw(second.iter().map(|(x, y, c)| (*x, *y, c)))
        .unwrap();
    let raw = sink.take();
    assert_eq!(printed(&raw), "👍🏽    Z");
    assert_eq!(moves_after_joined_emoji(&raw), Vec::<String>::new());
}

#[test]
fn styles_still_follow_each_cell() {
    let sink = Sink::default();
    let mut term = terminal(&sink, 20, 1);
    term.draw(|frame| {
        let buf = frame.buffer_mut();
        buf.set_string(0, 0, "👨‍👩‍👧‍👦", Style::default().fg(Color::Red));
        buf.set_string(2, 0, "ab", Style::default().fg(Color::Blue));
    })
    .unwrap();
    let raw = String::from_utf8(sink.take()).unwrap();
    assert!(
        raw.starts_with(
            "\x1b[1;1H\x1b[38;5;1;49m👨\u{200d}👩\u{200d}👧\u{200d}👦\x1b[38;5;4;49mab"
        ),
        "{raw:?}"
    );
}
