mod common;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::transcript::CellKind;
use metacodes_tui::view;

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn project() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    let names = "alpha.rs beta.rs build.rs cargo.toml data.json docs.md main.rs makefile notes.txt readme.md setup.py src.rs";
    for name in names.split(' ') {
        std::fs::write(dir.path().join(name), "").unwrap();
    }
    dir
}

fn typed(d: &mut Driver, text: &str) {
    for ch in text.chars() {
        d.event(key(KeyCode::Char(ch)));
        d.state.clock += std::time::Duration::from_millis(40);
        d.event(Event::Tick);
    }
}

fn fill_transcript(d: &mut Driver) {
    for n in 0..60 {
        d.state
            .transcript
            .push(CellKind::ResultDim, &format!("earlier line {n}"));
    }
    d.state.transcript.scroll_to_bottom();
}

fn input_y(d: &Driver) -> u16 {
    view::layout(&d.state).input.y
}

fn menu_texts(d: &Driver) -> Vec<String> {
    view::menu_lines(&d.state, d.state.width)
        .iter()
        .map(|line| line.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect()
}

fn highlighted_row(d: &Driver) -> Option<usize> {
    view::menu_lines(&d.state, d.state.width)
        .iter()
        .position(|line| {
            line.spans
                .get(1)
                .is_some_and(|s| s.style == view::theme::accent())
        })
}

fn desc_columns(d: &Driver) -> Vec<usize> {
    let cmds = d.state.slash_menu();
    menu_texts(d)
        .iter()
        .filter(|row| !row.trim().is_empty())
        .map(|row| {
            let name = row.trim_start().split(' ').next().unwrap();
            let cmd = cmds.iter().find(|c| c.name == name).unwrap();
            let head: String = cmd.desc.english().chars().take(6).collect();
            row.rfind(&head).unwrap()
        })
        .collect()
}

#[test]
fn the_input_box_stays_put_while_typing_narrows_the_slash_menu() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    fill_transcript(&mut d);
    let closed = input_y(&d);
    typed(&mut d, "/");
    let open = input_y(&d);
    assert!(open < closed);
    let rows = menu_texts(&d).len();
    for ch in "mod".chars() {
        typed(&mut d, &ch.to_string());
        assert_eq!(input_y(&d), open, "after {:?}", d.state.composer.text());
        assert_eq!(
            menu_texts(&d).len(),
            rows,
            "after {:?}",
            d.state.composer.text()
        );
    }
    assert!(menu_texts(&d).iter().any(|r| r.trim().is_empty()));
    for _ in 0..4 {
        d.event(key(KeyCode::Backspace));
    }
    assert!(menu_texts(&d).is_empty());
    assert_eq!(input_y(&d), closed);
}

#[test]
fn the_input_box_stays_put_while_typing_narrows_the_file_menu() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    fill_transcript(&mut d);
    typed(&mut d, "see @");
    let open = input_y(&d);
    assert_eq!(menu_texts(&d).len(), 10);
    for ch in "ma".chars() {
        typed(&mut d, &ch.to_string());
        assert_eq!(input_y(&d), open, "after {:?}", d.state.composer.text());
    }
    d.event(key(KeyCode::Esc));
    assert!(menu_texts(&d).is_empty());
    assert!(input_y(&d) > open);
}

#[test]
fn the_menu_grows_when_more_commands_match_than_it_opened_with() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    d.event(Event::Paste("/mod".into()));
    let narrow = menu_texts(&d).len();
    assert!(narrow < 10);
    for _ in 0..3 {
        d.event(key(KeyCode::Backspace));
    }
    assert_eq!(menu_texts(&d).len(), 10);
    typed(&mut d, "mod");
    assert_eq!(menu_texts(&d).len(), 10);
}

#[test]
fn the_description_column_stays_put_while_the_slash_menu_scrolls() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "/");
    let total = d.state.slash_menu().len();
    assert!(total > 10);
    let first = desc_columns(&d);
    let column = first[0];
    for _ in 0..total {
        d.event(key(KeyCode::Down));
        let cols = desc_columns(&d);
        assert!(
            cols.iter().all(|&c| c == column),
            "sel {}: {cols:?} vs {column}",
            d.state.menu_sel
        );
    }
}

#[test]
fn up_after_scrolling_past_a_page_moves_the_highlight_not_the_window() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "/");
    for _ in 0..12 {
        d.event(key(KeyCode::Down));
    }
    assert_eq!(highlighted_row(&d), Some(9));
    let window = menu_texts(&d);
    d.event(key(KeyCode::Up));
    assert_eq!(menu_texts(&d), window);
    assert_eq!(highlighted_row(&d), Some(8));
    for row in (0..8).rev() {
        d.event(key(KeyCode::Up));
        assert_eq!(menu_texts(&d), window);
        assert_eq!(highlighted_row(&d), Some(row));
    }
    d.event(key(KeyCode::Up));
    assert_eq!(highlighted_row(&d), Some(0));
    assert_ne!(menu_texts(&d), window);
    assert_eq!(menu_texts(&d)[1], window[0]);
}

#[test]
fn up_after_scrolling_past_a_page_keeps_the_file_menu_window() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "see @");
    for _ in 0..11 {
        d.event(key(KeyCode::Down));
    }
    let window = menu_texts(&d);
    assert_eq!(highlighted_row(&d), Some(9));
    d.event(key(KeyCode::Up));
    assert_eq!(menu_texts(&d), window);
    assert_eq!(highlighted_row(&d), Some(8));
}

fn burst(d: &mut Driver, text: &str) {
    for ch in text.chars() {
        d.event(key(KeyCode::Char(ch)));
        d.state.clock += std::time::Duration::from_micros(100);
    }
}

#[test]
fn a_burst_inserted_on_the_tick_starts_the_highlight_on_the_first_match() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "/");
    for _ in 0..15 {
        d.event(key(KeyCode::Down));
    }
    assert_eq!(d.state.menu_sel, 15);
    burst(&mut d, "mod");
    d.state.clock += std::time::Duration::from_millis(200);
    d.event(Event::Tick);
    assert_eq!(d.state.composer.text(), "/mod");
    assert_eq!(d.state.menu_sel, 0);
    assert_eq!(highlighted_row(&d), Some(0));
}

#[test]
fn a_burst_inserted_before_an_arrow_key_restarts_the_highlight_first() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "/");
    for _ in 0..15 {
        d.event(key(KeyCode::Down));
    }
    burst(&mut d, "mod");
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), "/mod");
    assert_eq!(d.state.menu_sel, 1);
    assert_eq!(highlighted_row(&d), Some(1));
}

#[test]
fn the_file_menu_highlights_its_last_entry_when_files_vanish_under_the_selection() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "see @");
    for _ in 0..11 {
        d.event(key(KeyCode::Down));
    }
    for name in
        "build.rs cargo.toml data.json docs.md main.rs makefile notes.txt readme.md setup.py"
            .split(' ')
    {
        std::fs::remove_file(dir.path().join(name)).unwrap();
    }
    d.event(Event::Tick);
    assert_eq!(
        menu_texts(&d)[..3],
        ["  + alpha.rs", "  + beta.rs", "  + src.rs"]
    );
    assert_eq!(highlighted_row(&d), Some(2));
}
