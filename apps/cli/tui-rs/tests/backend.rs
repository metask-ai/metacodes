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
fn a_mixed_cjk_and_ascii_row_is_written_whole_from_its_first_column_and_its_tail_erased() {
    let sink = Sink::default();
    let mut term = terminal(&sink, 40, 4);
    paint(
        &mut term,
        &[(0, 0, "你好 hello world 测试 abc"), (2, 2, "plain")],
    );
    sink.take();
    paint(
        &mut term,
        &[(0, 0, "你好 hello world 测试 xyz"), (2, 2, "plain")],
    );
    let raw = sink.take();
    assert_eq!(moves(&raw), ["1;1".to_string()]);
    assert_eq!(printed(&raw), "你好 hello world 测试 xyz");
    let text = String::from_utf8_lossy(&raw);
    assert!(
        text.contains("xyz\x1b[39m\x1b[49m\x1b[59m\x1b[0m\x1b[K"),
        "{text:?}"
    );
}

#[test]
fn a_row_with_ambiguous_punctuation_is_written_whole() {
    let sink = Sink::default();
    let mut term = terminal(&sink, 40, 2);
    paint(&mut term, &[(0, 0, "* Tuning… (4s · 260 tokens)")]);
    sink.take();
    paint(&mut term, &[(0, 0, "* Tuning… (5s · 270 tokens)")]);
    let raw = sink.take();
    assert_eq!(moves(&raw), ["1;1".to_string()]);
    assert_eq!(printed(&raw), "* Tuning… (5s · 270 tokens)");
}

#[test]
fn plain_rows_are_still_written_cell_by_cell() {
    let sink = Sink::default();
    let mut term = terminal(&sink, 40, 2);
    paint(&mut term, &[(0, 0, "abcdefghij")]);
    sink.take();
    paint(&mut term, &[(0, 0, "Xbcdefghij")]);
    let raw = sink.take();
    assert_eq!(moves(&raw), ["1;1".to_string()]);
    assert_eq!(printed(&raw), "X");
    assert!(!String::from_utf8_lossy(&raw).contains("\x1b[K"));
}

#[test]
fn a_cell_hidden_under_a_wide_character_is_not_written_back() {
    let sink = Sink::default();
    let mut term = terminal(&sink, 20, 1);
    paint(&mut term, &[(0, 0, "ab")]);
    paint(&mut term, &[(0, 0, "你")]);
    sink.take();
    paint(&mut term, &[(0, 0, "x"), (3, 0, "👍")]);
    let raw = sink.take();
    assert_eq!(printed(&raw), "x  👍");
}

#[test]
fn a_gap_between_changes_after_a_plain_cell_is_still_a_move() {
    let sink = Sink::default();
    let mut term = terminal(&sink, 40, 2);
    paint(&mut term, &[(0, 0, "abcdefghij")]);
    sink.take();
    paint(&mut term, &[(0, 0, "Xbcdefghi?")]);
    let raw = sink.take();
    assert_eq!(moves(&raw)[..2], ["1;1".to_string(), "1;10".to_string()]);
    assert_eq!(printed(&raw), "X?");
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

#[derive(Clone, Copy, PartialEq)]
enum Shown {
    Char(char),
    Tail,
}

struct WideAmbiguousConsole {
    width: usize,
    rows: Vec<Vec<Shown>>,
    x: usize,
    y: usize,
}

impl WideAmbiguousConsole {
    const DRAWN_WIDE: &str = "…·•“”‘’—";

    fn new(width: usize, height: usize) -> Self {
        Self {
            width,
            rows: vec![vec![Shown::Char(' '); width]; height],
            x: 0,
            y: 0,
        }
    }

    fn cells(c: char) -> usize {
        use unicode_width::UnicodeWidthChar;
        if Self::DRAWN_WIDE.contains(c) {
            2
        } else {
            c.width().unwrap_or(0)
        }
    }

    fn blank(&mut self, x: usize) {
        let row = &mut self.rows[self.y];
        match row[x] {
            Shown::Tail => row[x - 1] = Shown::Char(' '),
            Shown::Char(c) if Self::cells(c) == 2 && x + 1 < self.width => {
                row[x + 1] = Shown::Char(' ')
            }
            Shown::Char(_) => {}
        }
        row[x] = Shown::Char(' ');
    }

    fn put(&mut self, c: char) {
        let cells = Self::cells(c);
        let x = self.x.min(self.width - 1);
        if cells == 0 || x + cells > self.width {
            return;
        }
        (x..x + cells).for_each(|at| self.blank(at));
        self.rows[self.y][x] = Shown::Char(c);
        if cells == 2 {
            self.rows[self.y][x + 1] = Shown::Tail;
        }
        self.x = x + cells;
    }

    fn feed(&mut self, raw: &[u8]) {
        let text = String::from_utf8_lossy(raw);
        let mut chars = text.chars();
        while let Some(c) = chars.next() {
            if c != '\x1b' {
                self.put(c);
                continue;
            }
            if chars.next() != Some('[') {
                continue;
            }
            let mut params = String::new();
            let end = chars
                .by_ref()
                .find(|n| {
                    let done = ('\x40'..='\x7e').contains(n);
                    if !done {
                        params.push(*n);
                    }
                    done
                })
                .unwrap_or(' ');
            match end {
                'H' => {
                    let mut at = params.split(';').map(|n| n.parse().unwrap_or(1));
                    self.y = at.next().unwrap_or(1) - 1;
                    self.x = at.next().unwrap_or(1) - 1;
                }
                'K' => {
                    let from = self.x.min(self.width);
                    self.rows[self.y][from..].fill(Shown::Char(' '));
                }
                _ => {}
            }
        }
    }

    fn ink(&self, y: usize) -> String {
        self.rows[y]
            .iter()
            .filter_map(|cell| match cell {
                Shown::Char(c) if *c != ' ' => Some(*c),
                _ => None,
            })
            .collect()
    }
}

#[test]
fn a_console_that_draws_ambiguous_punctuation_wide_keeps_no_stale_fragments() {
    let lines = [
        "“斜杠”命令有：",
        "  /permissions 权限",
        "— /commit 提交",
        "你问的应该是 REPL",
        "  /compact 压缩“上下文”",
        "• /model 选模型",
        "  /help 帮助……",
        "/status 状态",
        "* Tuning… (4s · 260 tokens)",
    ];
    let (width, height) = (30u16, 4u16);
    let sink = Sink::default();
    let mut term = terminal(&sink, width, height);
    let mut console = WideAmbiguousConsole::new(width.into(), height.into());
    for top in 0..lines.len() {
        let shown: Vec<&str> = (0..usize::from(height))
            .map(|y| lines.get(top + y).copied().unwrap_or(""))
            .collect();
        let rows: Vec<(u16, u16, &str)> = shown
            .iter()
            .enumerate()
            .map(|(y, line)| (0, y as u16, *line))
            .collect();
        paint(&mut term, &rows);
        console.feed(&sink.take());
        for (y, line) in shown.iter().enumerate() {
            let ink: String = line.chars().filter(|c| *c != ' ').collect();
            assert_eq!(console.ink(y), ink, "frame {top} row {y}");
        }
    }
}

struct XtermRow {
    width: usize,
    cells: Vec<char>,
    x: usize,
    wrap_pending: bool,
}

impl XtermRow {
    fn new(width: usize) -> Self {
        Self {
            width,
            cells: vec![' '; width],
            x: 0,
            wrap_pending: false,
        }
    }

    fn put(&mut self, c: char) {
        use unicode_width::UnicodeWidthChar;
        let cells = c.width().unwrap_or(0);
        if cells == 0 || self.wrap_pending || self.x + cells > self.width {
            return;
        }
        self.cells[self.x] = c;
        if cells == 2 {
            self.cells[self.x + 1] = '\0';
        }
        if self.x + cells == self.width {
            self.x = self.width - 1;
            self.wrap_pending = true;
        } else {
            self.x += cells;
        }
    }

    fn feed(&mut self, raw: &[u8]) {
        let text = String::from_utf8_lossy(raw);
        let mut chars = text.chars();
        while let Some(c) = chars.next() {
            if c != '\x1b' {
                self.put(c);
                continue;
            }
            if chars.next() != Some('[') {
                continue;
            }
            let mut params = String::new();
            let end = chars
                .by_ref()
                .find(|n| {
                    let done = ('\x40'..='\x7e').contains(n);
                    if !done {
                        params.push(*n);
                    }
                    done
                })
                .unwrap_or(' ');
            match end {
                'H' => {
                    let col: usize = params
                        .split(';')
                        .nth(1)
                        .and_then(|n| n.parse().ok())
                        .unwrap_or(1);
                    self.x = col - 1;
                    self.wrap_pending = false;
                }
                'K' => {
                    let from = if self.cells.get(self.x) == Some(&'\0') {
                        self.x - 1
                    } else {
                        self.x
                    };
                    self.cells[from..].fill(' ');
                    self.wrap_pending = false;
                }
                _ => {}
            }
        }
    }

    fn ink(&self) -> String {
        self.cells
            .iter()
            .filter(|c| !matches!(c, ' ' | '\0'))
            .collect()
    }
}

fn sized(sink: &Sink, width: u16, height: u16) -> Terminal<RowBackend<Sink>> {
    Terminal::with_options(
        RowBackend::with_size(sink.clone(), ratatui::layout::Size::new(width, height)),
        ratatui::TerminalOptions {
            viewport: ratatui::Viewport::Fullscreen,
        },
    )
    .unwrap()
}

#[test]
fn a_row_written_whole_up_to_the_last_column_keeps_its_last_cell() {
    for row in ["中文 abcdefg", "abcdefgh中文", "⏎ abcdefghij"] {
        let sink = Sink::default();
        let mut term = sized(&sink, 12, 2);
        paint(&mut term, &[(0, 0, row)]);
        let mut console = XtermRow::new(12);
        console.feed(&sink.take());
        let ink: String = row.chars().filter(|c| *c != ' ').collect();
        assert_eq!(console.ink(), ink, "{row:?}");
    }
}

#[test]
fn a_row_that_shrinks_from_the_last_column_leaves_no_old_tail() {
    let sink = Sink::default();
    let mut term = sized(&sink, 12, 2);
    let mut console = XtermRow::new(12);
    paint(&mut term, &[(0, 0, "中文 abcdefg")]);
    console.feed(&sink.take());
    paint(&mut term, &[(0, 0, "中文 ab")]);
    console.feed(&sink.take());
    assert_eq!(console.ink(), "中文ab");
}
