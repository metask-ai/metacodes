mod common;

use std::io::Write;
use std::path::Path;
use std::sync::Arc;
use std::sync::Mutex;

use common::Driver;
use metacodes_tui::text::markdown;
use metacodes_tui::view;
use metacodes_tui::view::hyperlink;
use ratatui::Terminal;
use ratatui::TerminalOptions;
use ratatui::Viewport;
use ratatui::backend::CrosstermBackend;
use ratatui::layout::Rect;

#[test]
fn link_targets_become_urls_like_zig() {
    assert_eq!(
        markdown::link_url("/Users/me/.export/credentials.txt").as_deref(),
        Some("file:///Users/me/.export/credentials.txt")
    );
    assert_eq!(
        markdown::link_url("/repo/src/render.zig:42").as_deref(),
        Some("file:///repo/src/render.zig")
    );
    assert_eq!(
        markdown::link_url("https://example.com/a?b=1").as_deref(),
        Some("https://example.com/a?b=1")
    );
    assert_eq!(
        markdown::link_url("C:\\work\\a.zig:3").as_deref(),
        Some("file:///C:/work/a.zig")
    );
    assert_eq!(
        markdown::link_url("/tmp/my notes.txt"),
        None,
        "a target with a space is not a link"
    );
    assert_eq!(
        markdown::link_url("/tmp/笔记.txt").as_deref(),
        Some("file:///tmp/%E7%AC%94%E8%AE%B0.txt")
    );
    assert_eq!(markdown::link_url("#anchor"), None);
    assert_eq!(markdown::link_url("mailto:a@b.c"), None);

    let cwd = std::env::current_dir().unwrap();
    let expected = markdown::link_url(&cwd.join("src/main.zig").display().to_string())
        .expect("an absolute path is a link");
    assert!(expected.starts_with("file:///"), "{expected}");
    assert!(expected.ends_with("/src/main.zig"), "{expected}");
    assert_eq!(
        markdown::link_url("./src/main.zig:10:2").as_deref(),
        Some(expected.as_str())
    );
    assert_eq!(
        markdown::code_span_url("src/main.zig:10").as_deref(),
        Some(expected.as_str())
    );
    assert_eq!(markdown::code_span_url("Makefile"), None);
    assert_eq!(markdown::code_span_url("cargo test"), None);
    assert_eq!(markdown::code_span_url("--verbose"), None);
    assert_eq!(markdown::code_span_url("a::b"), None);
    assert_eq!(
        markdown::code_span_url("/etc/hosts").as_deref(),
        Some("file:///etc/hosts")
    );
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

impl Sink {
    fn bytes(&self) -> Vec<u8> {
        self.0.lock().unwrap().clone()
    }
}

fn terminal(d: &Driver, sink: &Sink) -> Terminal<CrosstermBackend<Sink>> {
    Terminal::with_options(
        CrosstermBackend::new(sink.clone()),
        TerminalOptions {
            viewport: Viewport::Fixed(Rect::new(0, 0, d.state.width, d.state.height)),
        },
    )
    .unwrap()
}

const REPLY: &str =
    "user q\nassistant 看 [the docs](https://example.com/docs) 和 `/etc/hosts` 再说。\nend\n";

fn replied() -> Driver {
    let mut d = Driver::new(REPLY, 60, 12, Path::new("/work/project"));
    d.advance(3);
    d
}

fn draw_bytes(d: &Driver) -> Vec<u8> {
    let sink = Sink::default();
    let mut term = terminal(d, &sink);
    term.draw(|f| view::render(&d.state, f)).unwrap();
    sink.bytes()
}

fn replay(bytes: &[u8], d: &Driver) -> Vec<String> {
    let mut parser = vt100::Parser::new(d.state.height, d.state.width, 0);
    parser.process(bytes);
    parser.screen().rows(0, d.state.width).collect()
}

#[test]
fn links_are_wrapped_in_osc8_without_moving_the_text() {
    let mut d = replied();
    let plain = d.rows();
    let line = plain
        .iter()
        .find(|l| l.contains("the docs"))
        .cloned()
        .unwrap_or_else(|| panic!("{plain:#?}"));
    assert!(
        line.starts_with("⏺ 看 the docs 和 /etc/hosts 再说。"),
        "{line}"
    );

    d.state.hyperlinks = true;
    let bytes = draw_bytes(&d);
    let text = String::from_utf8_lossy(&bytes);
    let web = format!(
        "{}https://example.com/docs{}",
        hyperlink::OPEN_PREFIX,
        hyperlink::OPEN_SUFFIX
    );
    let file = format!(
        "{}file:///etc/hosts{}",
        hyperlink::OPEN_PREFIX,
        hyperlink::OPEN_SUFFIX
    );
    assert_eq!(text.matches(&web).count(), "the docs".len(), "{text:?}");
    assert_eq!(text.matches(&file).count(), "/etc/hosts".len(), "{text:?}");
    assert!(
        text.contains(&format!("{web}t{}", hyperlink::CLOSE)),
        "{text:?}"
    );
    assert!(!text.contains("\x1b[58"), "{text:?}");

    let screen = replay(&bytes, &d);
    let row = screen
        .iter()
        .find(|l| l.contains("the docs"))
        .unwrap_or_else(|| panic!("{screen:#?}"));
    assert_eq!(row.trim_end(), line.trim_end());
}

#[test]
fn links_stay_plain_when_hyperlinks_are_off() {
    let d = replied();
    let bytes = draw_bytes(&d);
    let text = String::from_utf8_lossy(&bytes);
    assert!(!text.contains("\x1b]8;"), "{text:?}");
    assert!(!text.contains("\x1b[58"), "{text:?}");
}

#[test]
fn a_wide_character_link_keeps_its_two_columns() {
    let mut d = Driver::new(
        "user q\nassistant [文档](https://example.com/zh)后面\nend\n",
        40,
        10,
        Path::new("/work/project"),
    );
    d.advance(3);
    let plain = d.rows();
    let line = plain
        .iter()
        .find(|l| l.contains("文档"))
        .cloned()
        .unwrap_or_else(|| panic!("{plain:#?}"));
    d.state.hyperlinks = true;
    let bytes = draw_bytes(&d);
    let screen = replay(&bytes, &d);
    let row = screen
        .iter()
        .find(|l| l.contains("文档"))
        .unwrap_or_else(|| panic!("{screen:#?}"));
    assert_eq!(row.trim_end(), line.trim_end());
    let text = String::from_utf8_lossy(&bytes);
    assert_eq!(
        text.matches("https://example.com/zh").count(),
        2,
        "{text:?}"
    );
}

#[test]
fn a_redrawn_frame_resends_nothing_for_unchanged_links() {
    let mut d = replied();
    d.state.hyperlinks = true;
    let sink = Sink::default();
    let mut term = terminal(&d, &sink);
    term.draw(|f| view::render(&d.state, f)).unwrap();
    let first = sink.bytes().len();
    term.draw(|f| view::render(&d.state, f)).unwrap();
    let all = sink.bytes();
    let again = &all[first..];
    assert!(
        !String::from_utf8_lossy(again).contains("\x1b]8;"),
        "{:?}",
        String::from_utf8_lossy(again)
    );
}
