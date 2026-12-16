mod common;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::skills::Catalog;
use metacodes_tui::app::skills::SkillRow;
use metacodes_tui::app::skills::SkillState;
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

#[test]
fn moving_down_past_the_window_scrolls_the_list_to_the_selection() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 80, 24, dir.path());
    let skills = (0..30)
        .map(|i| SkillRow {
            name: format!("skill-{i:02}"),
            description: String::new(),
            scope: "user".into(),
            user_invocable: true,
        })
        .collect();
    let catalog = Catalog {
        skills,
        issue_count: 0,
        issues: Vec::new(),
    };
    d.state.skills_dialog = Some(SkillsDialog::new(Some(catalog), vec![SkillState::Off; 30]));
    for _ in 0..20 {
        d.event(Event::Key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE)));
    }
    let dialog = d.state.skills_dialog.as_ref().unwrap();
    assert!(dialog.top > 0, "top = {}", dialog.top);
    let rows: Vec<String> = metacodes_tui::view::skills::lines(dialog, 80, 24)
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect();
    assert!(rows.iter().any(|l| l.contains("skill-20")), "{rows:#?}");
}

#[test]
fn a_paste_reaches_the_skills_search_over_the_agent_switcher() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = open_skills(dir.path());
    d.state.switcher.view = metacodes_tui::app::agents::AgentView::List;
    d.event(Event::Paste("review".into()));
    assert_eq!(query(&d), "review");
}
