mod common;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::skills::SkillsDialog;

fn open_skills(dir: &std::path::Path) -> Driver {
    let mut d = Driver::new("user go\nassistant done\nend\n", 80, 30, dir);
    d.state.skills_dialog = Some(SkillsDialog::new(None, Vec::new()));
    d
}

fn query(d: &Driver) -> String {
    d.state.skills_dialog.as_ref().unwrap().query.clone()
}

#[test]
fn a_paste_lands_in_the_skills_search_box() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = open_skills(dir.path());
    d.event(Event::Paste("review".into()));
    assert_eq!(query(&d), "review");
}

#[test]
fn an_alt_letter_is_not_typed_into_the_skills_search_box() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = open_skills(dir.path());
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('x'),
        KeyModifiers::ALT,
    )));
    assert_eq!(query(&d), "");
}
