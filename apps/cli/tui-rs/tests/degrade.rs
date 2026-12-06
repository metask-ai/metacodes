mod common;

use std::path::Path;

use common::*;
use metacodes_tui::view;
use unicode_width::UnicodeWidthStr;

fn questions(n: usize) -> String {
    let qs: Vec<String> = (1..=n)
        .map(|i| {
            format!(
                r#"{{"question":"Question {i}?","header":"Header number {i}","multi":false,"options":[{{"label":"A{i}","description":"","preview":""}}]}}"#
            )
        })
        .collect();
    format!("ask [{}]", qs.join(","))
}

#[test]
fn a_narrow_ask_dialog_shows_one_chip_and_the_position() {
    let mut d = Driver::new(
        &format!("user q\n{}\nend\n", questions(4)),
        40,
        24,
        Path::new("/work"),
    );
    d.advance(2);
    let lines = view::dialog::lines(&d.state, 40);
    assert_eq!(
        lines[0].to_string(),
        "←  ☐ Header numb…  (1/4)  ✔ Submit  →"
    );
    let wide = view::dialog::lines(&d.state, 120);
    assert!(
        wide[0]
            .to_string()
            .contains("☐ Header numb…  ☐ Header numb…")
    );
}

#[test]
fn the_panel_leaves_eight_rows_and_stops_at_twelve() {
    assert_eq!(view::panel::budget(8), 0);
    assert_eq!(view::panel::budget(14), 6);
    assert_eq!(view::panel::budget(20), 12);
    assert_eq!(view::panel::budget(60), 12);
}

#[test]
fn the_footer_never_reaches_the_last_column() {
    for cols in [10u16, 20, 30, 50] {
        let mut d = Driver::new("", cols, 24, Path::new("/work"));
        d.state.info.permission_mode = "acceptEdits".into();
        let line = view::footer_line(&d.state).to_string();
        assert!(line.width() < cols as usize, "{cols}: {line:?}");
    }
}
