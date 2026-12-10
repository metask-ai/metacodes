mod common;

use std::num::NonZeroUsize;
use std::path::Path;
use std::time::Duration;

use common::*;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::dispatch;
use metacodes_tui::app::run::settle_variant;
use metacodes_tui::app::run::startup_variant;
use metacodes_tui::app::run::wants_background_probe;
use metacodes_tui::term::clipboard::CopyNotice;
use metacodes_tui::term::probe;
use metacodes_tui::view;
use metacodes_tui::view::color::ColorCapability;
use metacodes_tui::view::theme::Look;
use metacodes_tui::view::theme::Theme;
use metacodes_tui::view::theme::Variant;
use ratatui::Terminal;
use ratatui::backend::TestBackend;
use ratatui::buffer::Buffer;
use ratatui::style::Color;
use ratatui::style::Modifier;

const TASKS: &str = r#"tasks {"tasks":[{"id":"1","subject":"Write tests","active_form":"Writing tests","status":"in_progress","claim_seq":1},{"id":"2","subject":"Ship it","status":"pending"},{"id":"3","subject":"Plan","status":"completed"}]}
"#;

fn buffer(d: &Driver) -> Buffer {
    let mut term = Terminal::new(TestBackend::new(d.state.width, d.state.height)).unwrap();
    term.draw(|f| view::render(&d.state, f)).unwrap();
    term.backend().buffer().clone()
}

fn typed(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.to_string()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn last_result(d: &Driver) -> String {
    d.state.transcript.cells().last().unwrap().text.clone()
}

fn with_theme(variant: Variant, cap: ColorCapability) -> Driver {
    let mut d = Driver::new(
        "user hi\nassistant hello\nend\n",
        60,
        20,
        Path::new("/work/project"),
    );
    d.advance(3);
    d.state.theme = Theme::new(variant, cap);
    d
}

#[test]
fn theme_selection_follows_the_zig_table() {
    assert_eq!(
        Look::select(Variant::Auto, ColorCapability::Truecolor),
        Look::Dark
    );
    assert_eq!(
        Look::select(Variant::Light, ColorCapability::Basic16),
        Look::Light
    );
    assert_eq!(
        Look::select(Variant::Dark, ColorCapability::None),
        Look::NoColor
    );
    assert_eq!(
        Look::select(Variant::Light, ColorCapability::None),
        Look::NoColor
    );
    assert_eq!(
        Look::select(Variant::Monochrome, ColorCapability::None),
        Look::Monochrome
    );
    assert_eq!(
        Look::select(Variant::Monochrome, ColorCapability::Truecolor),
        Look::Monochrome
    );
    assert!(Look::NoColor.unicode());
    assert!(!Look::Monochrome.unicode());
    assert_eq!(Variant::parse("mono"), Some(Variant::Monochrome));
    assert_eq!(Variant::parse("monochrome"), Some(Variant::Monochrome));
    assert_eq!(Variant::parse("solarized"), None);
}

#[test]
fn no_color_drops_every_color_but_keeps_the_unicode_rules() {
    let d = with_theme(Variant::Dark, ColorCapability::None);
    let buf = buffer(&d);
    assert!(
        buf.content()
            .iter()
            .all(|c| c.fg == Color::Reset && c.bg == Color::Reset)
    );
    assert!(
        buf.content()
            .iter()
            .all(|c| !c.modifier.contains(Modifier::DIM))
    );
    let rows = d.rows();
    assert!(rows.iter().any(|r| r.starts_with("╭─ metacodes v")));
    assert!(rows.iter().any(|r| r.starts_with("────")));
}

#[test]
fn monochrome_draws_ascii_rules_and_boxes() {
    let d = with_theme(Variant::Monochrome, ColorCapability::Truecolor);
    let rows = d.rows();
    assert!(
        rows.iter().any(|r| r.starts_with("+- metacodes v")),
        "{rows:#?}"
    );
    assert!(rows.iter().any(|r| r.starts_with("------")), "{rows:#?}");
    assert!(rows.iter().any(|r| r.starts_with("|  ")), "{rows:#?}");
    for row in &rows {
        assert!(!row.contains(['─', '│', '╭', '╮', '╰', '╯']), "{row}");
    }
    let buf = buffer(&d);
    assert!(buf.content().iter().all(|c| c.fg == Color::Reset));
}

#[test]
fn light_swaps_cyan_and_blue_and_uses_the_light_syntax_colors() {
    let dark = with_theme(Variant::Dark, ColorCapability::Truecolor);
    let light = with_theme(Variant::Light, ColorCapability::Truecolor);
    let (db, lb) = (buffer(&dark), buffer(&light));
    let mut swapped = 0;
    for (a, b) in db.content().iter().zip(lb.content()) {
        if a.fg == Color::Cyan {
            assert_eq!(b.fg, Color::Blue);
            swapped += 1;
        }
    }
    assert!(swapped > 0);
    let mut buf = Buffer::empty(ratatui::layout::Rect::new(0, 0, 3, 1));
    buf[(0, 0)].set_fg(Color::Rgb(197, 134, 192));
    buf[(1, 0)].set_bg(Color::Indexed(22));
    buf[(2, 0)].set_fg(Color::Blue);
    let area = buf.area;
    view::theme::apply(&mut buf, area, Look::Light);
    assert_eq!(buf[(0, 0)].fg, Color::Rgb(175, 0, 219));
    assert_eq!(buf[(1, 0)].bg, Color::Indexed(194));
    assert_eq!(buf[(2, 0)].fg, Color::Cyan);
}

#[test]
fn copy_notices_take_the_accent_or_warn_color_and_fold_to_ascii_on_monochrome() {
    let chars = NonZeroUsize::new(2_207).unwrap();
    let copied = "✓ Copied 2,207 chars";
    let sent = "✓ Sent 2,207 chars to the terminal's clipboard";
    let tmux = "! tmux did not pass it on: set-clipboard on";
    let cases = [
        (CopyNotice::SystemClipboard { chars }, copied, Color::Cyan),
        (CopyNotice::TerminalClipboard { chars }, sent, Color::Cyan),
        (CopyNotice::TmuxDropped, tmux, Color::Yellow),
    ];
    for (notice, text, dark) in cases {
        let ascii = text.replace('✓', "+");
        let light = if dark == Color::Cyan {
            Color::Blue
        } else {
            dark
        };
        for (variant, cap, shown, fg) in [
            (Variant::Dark, ColorCapability::Truecolor, text, dark),
            (Variant::Light, ColorCapability::Truecolor, text, light),
            (Variant::Dark, ColorCapability::None, text, Color::Reset),
            (
                Variant::Monochrome,
                ColorCapability::Truecolor,
                ascii.as_str(),
                Color::Reset,
            ),
        ] {
            let mut d = with_theme(variant, cap);
            d.event(Event::Copied(Some(notice)));
            let buf = buffer(&d);
            let y = view::layout(&d.state).notice.y;
            let width = d.state.width;
            let row: String = (0..width).map(|x| buf[(x, y)].symbol()).collect();
            assert!(
                row.ends_with(shown) && row.starts_with(' '),
                "{variant:?} {cap:?}: {row:?}"
            );
            let start = width - shown.chars().count() as u16;
            for x in start..width {
                assert_eq!(buf[(x, y)].fg, fg, "{variant:?} {cap:?} column {x}");
            }
        }
    }
}

#[test]
fn monochrome_task_list_uses_bracket_boxes() {
    let mut d = Driver::new(&format!("user q\n{TASKS}"), 80, 24, Path::new("/work"));
    d.advance(2);
    let unicode: Vec<String> = view::activity_lines(&d.state, 80)
        .iter()
        .map(|l| l.to_string())
        .collect();
    assert!(unicode.iter().any(|l| l.contains("◼ Writing tests")));
    d.state.theme = Theme::new(Variant::Monochrome, ColorCapability::Truecolor);
    let ascii: Vec<String> = view::activity_lines(&d.state, 80)
        .iter()
        .map(|l| l.to_string())
        .collect();
    assert!(
        ascii.iter().any(|l| l.contains("[*] Writing tests")),
        "{ascii:#?}"
    );
    assert!(ascii.iter().any(|l| l.contains("[ ] Ship it")));
    assert!(ascii.iter().any(|l| l.contains("[x] Plan")));
}

#[test]
fn monochrome_spinner_turns_with_ascii_frames() {
    let mut d = Driver::new("user q\nassistant a\nend\n", 80, 24, Path::new("/work"));
    d.advance(2);
    d.state.theme = Theme::new(Variant::Monochrome, ColorCapability::Truecolor);
    let start = d.state.clock;
    let mut frames = Vec::new();
    for i in 0..4u64 {
        let now = start + Duration::from_millis(100 * i + 1);
        dispatch(&mut d.state, Event::Tick, now);
        let line = view::spinner_line(&d.state).unwrap().to_string();
        frames.push(line.chars().next().unwrap());
    }
    assert!(frames.iter().all(|c| "|/-\\".contains(*c)), "{frames:?}");
}

fn questions(n: usize) -> String {
    let qs: Vec<String> = (1..=n)
        .map(|i| {
            format!(
                r#"{{"question":"Question {i}?","header":"Header {i}","multi":{},"options":[{{"label":"A{i}","description":"","preview":""}},{{"label":"B{i}","description":"","preview":""}}]}}"#,
                i == 2
            )
        })
        .collect();
    format!("ask [{}]", qs.join(","))
}

#[test]
fn monochrome_ask_dialog_uses_bracket_chips() {
    let mut d = Driver::new(
        &format!("user q\n{}\nend\n", questions(2)),
        80,
        24,
        Path::new("/work"),
    );
    d.advance(2);
    d.state.theme = Theme::new(Variant::Monochrome, ColorCapability::Truecolor);
    let lines = view::dialog::lines(&d.state, 80);
    assert_eq!(
        lines[0].to_string(),
        "<  [ ] Header 1  [ ] Header 2  v Submit  >"
    );
    assert!(lines.iter().any(|l| l.to_string() == "> 1. A1"));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('1'),
        KeyModifiers::NONE,
    )));
    let lines = view::dialog::lines(&d.state, 80);
    assert_eq!(
        lines[0].to_string(),
        "<  [x] Header 1  [ ] Header 2  v Submit  >"
    );
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('1'),
        KeyModifiers::NONE,
    )));
    let lines: Vec<String> = view::dialog::lines(&d.state, 80)
        .iter()
        .map(|l| l.to_string())
        .collect();
    assert!(lines.iter().any(|l| l == "> 1. [x] A2"), "{lines:#?}");
}

#[test]
fn theme_command_shows_switches_and_saves() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 80, 24, dir.path());
    d.state.state_root = Some(dir.path().to_path_buf());
    d.state.theme = Theme::new(Variant::Dark, ColorCapability::Truecolor);
    typed(&mut d, "/theme");
    assert_eq!(
        last_result(&d),
        "Theme: dark\nAvailable: auto, dark, light, mono · /theme <name> to switch"
    );
    typed(&mut d, "/theme sepia");
    assert_eq!(
        last_result(&d),
        "Unknown theme 'sepia'. Available: auto, dark, light, mono"
    );
    typed(&mut d, "/theme mono");
    assert_eq!(last_result(&d), "Theme set to monochrome");
    assert_eq!(d.state.theme.look, Look::Monochrome);
    let saved: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(dir.path().join("config.json")).unwrap())
            .unwrap();
    assert_eq!(saved["theme"], "mono");
    assert!(d.rows().iter().any(|r| r.starts_with("------")));
    assert_eq!(
        startup_variant(false, Some(dir.path())),
        Variant::Monochrome
    );
    typed(&mut d, "/theme light");
    assert_eq!(last_result(&d), "Theme set to light");
    assert_eq!(startup_variant(false, Some(dir.path())), Variant::Light);
}

#[test]
fn theme_command_keeps_other_settings_and_says_when_it_cannot_save() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(
        dir.path().join("config.json"),
        r#"{"mouse": true, "theme": "dark"}"#,
    )
    .unwrap();
    let mut d = Driver::new("", 80, 24, dir.path());
    d.state.state_root = Some(dir.path().to_path_buf());
    typed(&mut d, "/theme light");
    let saved: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(dir.path().join("config.json")).unwrap())
            .unwrap();
    assert_eq!(saved["mouse"], true);
    assert_eq!(saved["theme"], "light");
    let blocker = dir.path().join("file");
    std::fs::write(&blocker, "x").unwrap();
    d.state.state_root = Some(blocker.join("root"));
    typed(&mut d, "/theme dark");
    assert!(
        last_result(&d).starts_with("Not saved: "),
        "{}",
        last_result(&d)
    );
    assert_eq!(d.state.theme.variant, Variant::Dark);
}

#[test]
fn startup_theme_takes_no_theme_then_the_saved_one_then_the_probe() {
    let dir = tempfile::tempdir().unwrap();
    assert_eq!(startup_variant(false, Some(dir.path())), Variant::Auto);
    assert_eq!(startup_variant(false, None), Variant::Auto);
    std::fs::write(dir.path().join("config.json"), r#"{"theme":"light"}"#).unwrap();
    assert_eq!(startup_variant(false, Some(dir.path())), Variant::Light);
    assert_eq!(startup_variant(true, Some(dir.path())), Variant::Monochrome);
    assert!(wants_background_probe(
        Variant::Auto,
        ColorCapability::Truecolor,
        false
    ));
    assert!(!wants_background_probe(
        Variant::Auto,
        ColorCapability::Truecolor,
        true
    ));
    assert!(!wants_background_probe(
        Variant::Auto,
        ColorCapability::None,
        false
    ));
    assert!(!wants_background_probe(
        Variant::Dark,
        ColorCapability::Truecolor,
        false
    ));
    assert_eq!(
        settle_variant(Variant::Auto, Some((255, 255, 255))),
        Variant::Light
    );
    assert_eq!(
        settle_variant(Variant::Auto, Some((30, 30, 30))),
        Variant::Dark
    );
    assert_eq!(settle_variant(Variant::Auto, None), Variant::Auto);
    assert_eq!(
        settle_variant(Variant::Light, Some((0, 0, 0))),
        Variant::Light
    );
}

#[test]
fn osc11_answers_parse_like_zig() {
    use view::theme::parse_osc11;
    assert_eq!(
        parse_osc11(b"\x1b]11;rgb:ffff/ffff/ffff\x07"),
        Some((255, 255, 255))
    );
    assert_eq!(
        parse_osc11(b"\x1b]11;rgb:1e1e/2020/2a2a\x1b\\"),
        Some((0x1e, 0x20, 0x2a))
    );
    assert_eq!(parse_osc11(b"rgb:f/8/0"), Some((0xff, 0x88, 0x00)));
    assert_eq!(parse_osc11(b"rgb:fff/800/000"), Some((0xff, 0x80, 0x00)));
    assert_eq!(parse_osc11(b"rgb:12/34/56"), Some((0x12, 0x34, 0x56)));
    assert_eq!(parse_osc11(b"rgb:12345/0/0"), None);
    assert_eq!(parse_osc11(b"rgb:zz/0/0"), None);
    assert_eq!(parse_osc11(b"nothing"), None);
    assert!(view::theme::is_light(200, 200, 200));
    assert!(!view::theme::is_light(128, 128, 128));
    let answer = probe::scan(b"\x1b]11;rgb:0000/0000/0000\x1b\\\x1b[?62;22c");
    assert!(answer.done);
    assert_eq!(answer.background, Some((0, 0, 0)));
    let silent = probe::scan(b"\x1b[?62;22c");
    assert!(silent.done);
    assert_eq!(silent.background, None);
    assert!(!probe::scan(b"\x1b]11;rgb:0000/0000/0000\x1b\\").done);
    assert_eq!(probe::QUERY, "\x1b]11;?\x07\x1b[c");
    assert_eq!(probe::OSC11_QUERY, "\x1b]11;?\x07");
}

#[test]
fn ascii_fold_matches_the_monochrome_glyphs() {
    assert_eq!(
        view::theme::fold_ascii("╭─ a │ ✓ ✗ → ⎿ • ✻ ⏺ ☐ ☒"),
        "+- a | + X -> \\ - ~ * [ ] [x]"
    );
}
