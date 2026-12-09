mod common;

use std::io::Write;
use std::path::Path;
use std::sync::Arc;
use std::sync::Mutex;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use crossterm::event::MouseButton;
use crossterm::event::MouseEvent;
use crossterm::event::MouseEventKind;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::terminal::Selection;
use metacodes_tui::app::terminal::selected_text;
use metacodes_tui::kernel::Slot;
use metacodes_tui::term::backend::RowBackend;
use metacodes_tui::term::backend::visible_symbol;
use metacodes_tui::view;
use metacodes_tui::view::hyperlink;
use ratatui::Terminal;
use ratatui::TerminalOptions;
use ratatui::Viewport;
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn signing_in(cols: u16, rows: u16, transcript: &str) -> Driver {
    let mut d = Driver::new("", cols, rows, Path::new("/work"));
    d.kernel.json.insert(
        Slot::AuthStatus,
        Ok(r#"{"metask":{"session":null},"providers":[]}"#.into()),
    );
    d.kernel.json.insert(Slot::LoginBegin, Ok("{}".into()));
    d.event(Event::Paste("/login metask".into()));
    d.event(key(KeyCode::Enter));
    d.kernel.json.insert(
        Slot::LoginPoll,
        Ok(serde_json::json!({
            "state": "running",
            "transcript": transcript,
            "accepts_pasted_address": true,
        })
        .to_string()),
    );
    d.event(Event::Tick);
    d
}

fn drawn(d: &Driver) -> Buffer {
    use ratatui::backend::TestBackend;
    let mut term = Terminal::new(TestBackend::new(d.state.width, d.state.height)).unwrap();
    term.draw(|f| view::render(&d.state, f)).unwrap();
    term.backend().buffer().clone()
}

fn row_text(buf: &Buffer, y: u16) -> String {
    let mut row = String::new();
    let mut x = 0;
    while x < buf.area.width {
        let symbol = visible_symbol(buf[(x, y)].symbol());
        row.push_str(symbol);
        x += unicode_width::UnicodeWidthStr::width(symbol).max(1) as u16;
    }
    row.trim_end().to_string()
}

fn screen(buf: &Buffer) -> String {
    (0..buf.area.height)
        .map(|y| row_text(buf, y))
        .collect::<Vec<_>>()
        .join("\n")
}

fn find(buf: &Buffer, word: &str) -> (u16, u16) {
    for y in 0..buf.area.height {
        let row = row_text(buf, y);
        if let Some(at) = row.find(word) {
            return (unicode_width::UnicodeWidthStr::width(&row[..at]) as u16, y);
        }
    }
    panic!("{word} not drawn:\n{}", screen(buf))
}

fn copied_from(d: &Driver, buf: &Buffer, start: (u16, u16), end: (u16, u16)) -> String {
    let joints = view::soft_wraps(&d.state);
    selected_text(
        buf,
        &Selection {
            anchor: start,
            focus: end,
        },
        &joints,
    )
}

fn address_rows(buf: &Buffer, start: (u16, u16), url: &str) -> (String, (u16, u16)) {
    let mut joined = String::new();
    let mut y = start.1;
    let mut last = start;
    while joined.len() < url.len() && y < buf.area.height {
        let row = row_text(buf, y);
        joined.push_str(&row);
        last = (
            unicode_width::UnicodeWidthStr::width(row.as_str()).saturating_sub(1) as u16,
            y,
        );
        y += 1;
    }
    (joined, last)
}

#[test]
fn an_address_with_control_characters_is_neither_linked_nor_printed() {
    let bad = "https://sign-in.invalid/a\u{1b}]8;;https://other.invalid\u{7}b";
    let mut d = signing_in(100, 40, &format!("Open this URL:\n{bad}\n"));
    d.state.hyperlinks = true;
    let buf = drawn(&d);
    let shown = screen(&buf);
    assert!(
        shown.contains("(the address has characters that cannot be shown)"),
        "{shown}"
    );
    assert!(!shown.contains("other.invalid"), "{shown}");
    for cell in buf.content.iter() {
        assert!(
            !cell.symbol().contains('\u{1b}'),
            "no escape reaches the screen: {:?}",
            cell.symbol()
        );
    }
    assert_eq!(view::overlay_link(&d.state), None);
}

#[test]
fn a_device_code_sentence_shows_the_whole_address_and_the_code() {
    let url = format!("https://device.invalid/activate/{}", "d".repeat(70));
    let mut d = signing_in(
        40,
        40,
        &format!("Open {url} and enter the code ABCD-1234\n"),
    );
    let buf = drawn(&d);
    let shown = screen(&buf);
    assert!(shown.contains("enter the code ABCD-1234"), "{shown}");
    let start = find(&buf, "https://device");
    assert_eq!(start.0, 0);
    let (joined, end) = address_rows(&buf, start, &url);
    assert_eq!(joined, url, "{shown}");
    assert_eq!(copied_from(&d, &buf, start, end), url);
    assert_eq!(view::overlay_link(&d.state).as_deref(), Some(url.as_str()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('y'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(d.terminal, vec![Effect::CopyText(url.clone())]);
}

#[test]
fn a_narrow_screen_splits_the_address_at_its_own_width() {
    let url = format!("https://narrow.invalid/{}", "n".repeat(40));
    let d = signing_in(16, 60, &format!("Open this URL:\n{url}\n"));
    let buf = drawn(&d);
    let start = find(&buf, "https://narrow");
    let (joined, end) = address_rows(&buf, start, &url);
    assert_eq!(joined, url, "{}", screen(&buf));
    assert_eq!(copied_from(&d, &buf, start, end), url);
}

#[test]
fn a_wide_character_at_the_edge_does_not_add_a_line_break_to_the_copy() {
    let url = "https://a.invalid/路径路径路径路径路径".to_string();
    let d = signing_in(21, 40, &format!("Open this URL:\n{url}\n"));
    let buf = drawn(&d);
    let start = find(&buf, "https://a.invalid");
    let (joined, end) = address_rows(&buf, start, &url);
    assert_eq!(joined, url, "{}", screen(&buf));
    assert!(
        unicode_width::UnicodeWidthStr::width(row_text(&buf, start.1).as_str()) < 21,
        "the first piece leaves its last column empty"
    );
    assert_eq!(copied_from(&d, &buf, start, end), url);
}

#[test]
fn a_screen_too_short_for_the_address_still_copies_it_whole() {
    let url = format!("https://short.invalid/{}", "s".repeat(200));
    let mut d = signing_in(30, 8, &format!("Open this URL:\n{url}\n"));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('y'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(d.terminal, vec![Effect::CopyText(url)]);
}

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

#[test]
fn the_written_frame_links_every_piece_to_the_whole_address_and_a_drag_copies_it() {
    let url = format!("https://linked.invalid/authorize?state={}", "q".repeat(60));
    let mut d = signing_in(50, 40, &format!("Open this URL:\n{url}\n"));
    d.state.hyperlinks = true;
    d.state.mouse = true;
    let sink = Sink::default();
    let mut term = Terminal::with_options(
        RowBackend::new(sink.clone()),
        TerminalOptions {
            viewport: Viewport::Fixed(Rect::new(0, 0, 50, 40)),
        },
    )
    .unwrap();
    let frame = term.draw(|f| view::render(&d.state, f)).unwrap();
    let buf = frame.buffer.clone();
    let written = String::from_utf8_lossy(&sink.0.lock().unwrap()).to_string();
    let open = format!("{}{url}{}", hyperlink::OPEN_PREFIX, hyperlink::OPEN_SUFFIX);
    let pieces = url.len().div_ceil(50);
    assert!(
        written.matches(&open).count() >= url.len(),
        "every cell of the {pieces} pieces links to the whole address"
    );
    assert_eq!(
        written.matches(&open).count(),
        written.matches(hyperlink::CLOSE).count(),
        "every link is closed"
    );
    let start = find(&buf, "https://linked");
    let (_, end) = address_rows(&buf, start, &url);
    let mouse = |kind, column, row| {
        Event::Mouse(MouseEvent {
            kind,
            column,
            row,
            modifiers: KeyModifiers::NONE,
        })
    };
    d.event(mouse(
        MouseEventKind::Down(MouseButton::Left),
        start.0,
        start.1,
    ));
    d.event(mouse(MouseEventKind::Drag(MouseButton::Left), end.0, end.1));
    d.event(mouse(MouseEventKind::Up(MouseButton::Left), end.0, end.1));
    let Some(Effect::CopySelection(sel)) = d.terminal.last().cloned() else {
        panic!("a drag copies: {:?}", d.terminal)
    };
    let joints = view::soft_wraps(&d.state);
    assert_eq!(selected_text(&buf, &sel, &joints), url);
}
