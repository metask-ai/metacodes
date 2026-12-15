mod common;

use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::agents::AgentView;
use metacodes_tui::transcript::CellKind;
use metacodes_tui::view;

const AGENTS: &str = r#"event {"agent_lifecycle":{"spawned":{"id":"a1","agent_type":"Explore","desc":"Find the config","foreground":true}}}
event {"agent_lifecycle":{"spawned":{"id":"a2","agent_type":"Plan","desc":"Read the docs","foreground":true}}}"#;

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn text(lines: &[ratatui::text::Line<'_>]) -> Vec<String> {
    lines
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect()
}

fn generating_with_agents() -> (Driver, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("user go\n{AGENTS}\nassistant working\nend\n"),
        80,
        30,
        dir.path(),
    );
    d.advance(3);
    (d, dir)
}

#[test]
fn footer_offers_the_switcher_only_when_agents_exist() {
    let (mut d, _dir) = generating_with_agents();
    let footer = text(&[view::footer_line(&d.state)]);
    assert_eq!(
        footer[0].split("  ").next().unwrap(),
        " esc to interrupt · ↓ to manage"
    );
    d.advance(2);
    assert!(!d.state.is_generating());
    let footer = text(&[view::footer_line(&d.state)]);
    assert_eq!(
        footer[0].split("  ").next().unwrap(),
        " ? for shortcuts · ← for agents"
    );
    d.event(Event::Paste("draft".into()));
    let footer = text(&[view::footer_line(&d.state)]);
    assert_eq!(footer[0].split("  ").next().unwrap(), "");
}

#[test]
fn down_during_a_reply_opens_the_list_on_the_first_agent() {
    let (mut d, _dir) = generating_with_agents();
    d.state.clock += Duration::from_secs(3);
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.switcher.view, AgentView::List);
    let lines = text(&view::agents::switcher_lines(&d.state, 80));
    assert_eq!(lines[0], "");
    assert!(lines[1].starts_with("  ⏺ main"), "{lines:#?}");
    assert!(
        lines[2].starts_with("❯ ◯ Explore  Find the config"),
        "{lines:#?}"
    );
    assert!(lines[2].ends_with("3s"));
    assert_eq!(lines[2].chars().count(), 80);
    assert!(lines[3].starts_with("  ◯ Plan  Read the docs"));
    d.event(key(KeyCode::Up));
    let lines = text(&view::agents::switcher_lines(&d.state, 80));
    assert!(lines[1].starts_with("❯ ⏺ main"), "{lines:#?}");
    assert!(lines[1].ends_with("↑/↓ to select · Enter to view"));
    assert_eq!(lines[1].chars().count(), 78, "{lines:#?}");
    assert!(lines[2].starts_with("  ◯ Explore  Find the config"));
    assert!(lines[2].ends_with("3s"));
    assert!(lines[3].starts_with("  ◯ Plan  Read the docs"));
    d.event(key(KeyCode::Down));
    let lines = text(&view::agents::switcher_lines(&d.state, 80));
    assert!(lines[2].starts_with("❯ ◯ Explore"));
    assert!(
        lines[1]
            .ends_with("Enter to view · x to stop · ctrl+x ctrl+k to stop all background tasks")
    );
    d.event(key(KeyCode::Down));
    let lines = text(&view::agents::switcher_lines(&d.state, 80));
    assert!(lines[3].starts_with("❯ ◯ Plan"));
    assert!(
        lines[1]
            .ends_with("Enter to view · x to stop · ctrl+x ctrl+k to stop all background tasks")
    );
    d.event(key(KeyCode::Char('q')));
    assert!(d.state.draft_is_empty(), "the list swallows other keys");
    d.event(key(KeyCode::Esc));
    assert_eq!(d.state.switcher.view, AgentView::Closed);
    assert!(
        d.state.is_generating(),
        "Esc closes the list, it does not interrupt"
    );
}

#[test]
fn left_on_an_empty_prompt_opens_the_list_without_a_cursor() {
    let (mut d, _dir) = generating_with_agents();
    d.advance(2);
    d.event(Event::Paste("x".into()));
    d.event(key(KeyCode::Left));
    assert_eq!(d.state.switcher.view, AgentView::Closed);
    d.event(key(KeyCode::Right));
    d.event(key(KeyCode::Backspace));
    assert!(d.state.draft_is_empty(), "{:?}", d.state.draft_text());
    d.event(key(KeyCode::Left));
    assert_eq!(d.state.switcher.view, AgentView::List);
    assert!(!d.state.switcher.selection_active);
    let lines = text(&view::agents::switcher_lines(&d.state, 80));
    assert!(lines[1].starts_with("  ⏺ main"));
    d.event(key(KeyCode::Up));
    d.event(key(KeyCode::Enter));
    assert_eq!(d.state.switcher.view, AgentView::Closed);
}

#[test]
fn enter_views_an_agent_and_page_keys_scroll_its_output() {
    let (mut d, _dir) = generating_with_agents();
    let output: Vec<String> = (1..=60).map(|i| format!("out {i}")).collect();
    d.kernel
        .agent_outputs
        .insert("a1".into(), output.join("\n"));
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    assert_eq!(d.state.switcher.view, AgentView::Viewing);
    let rows = view::agents::view_rows(&d.state);
    let lines = text(&view::agents::viewing_lines(&d.state, 80));
    assert!(lines[0].ends_with(" Find the config ──"), "{lines:#?}");
    assert!(lines[0].starts_with("────"));
    assert_eq!(lines.len(), rows + 1);
    assert_eq!(lines.last().unwrap(), "out 60");
    let switch = text(&view::agents::switcher_lines(&d.state, 80));
    assert!(switch[1].starts_with("  ◯ main"));
    assert!(switch[2].starts_with("❯ ⏺ Explore"));
    d.event(key(KeyCode::PageUp));
    let lines = text(&view::agents::viewing_lines(&d.state, 80));
    assert_eq!(lines.last().unwrap(), "out 50");
    d.event(key(KeyCode::PageDown));
    d.event(key(KeyCode::PageDown));
    let lines = text(&view::agents::viewing_lines(&d.state, 80));
    assert_eq!(lines.last().unwrap(), "out 60");
    d.event(key(KeyCode::Down));
    let switch = text(&view::agents::switcher_lines(&d.state, 80));
    assert!(
        switch[2].starts_with("  ⏺ Explore"),
        "↓ moves the cursor, not the viewed agent"
    );
    assert!(switch[3].starts_with("❯ ◯ Plan"));
    d.event(key(KeyCode::Enter));
    let lines = text(&view::agents::viewing_lines(&d.state, 80));
    assert!(lines[0].ends_with(" Read the docs ──"));
    assert_eq!(lines[1], "  (no output yet)");
    d.event(key(KeyCode::Esc));
    assert_eq!(d.state.switcher.view, AgentView::List);
}

#[test]
fn x_stops_the_selected_agent() {
    let (mut d, _dir) = generating_with_agents();
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Char('x')));
    assert_eq!(d.kernel.cancelled, vec!["a2".to_string()]);
    d.event(key(KeyCode::Up));
    d.event(key(KeyCode::Up));
    d.event(key(KeyCode::Char('x')));
    assert_eq!(
        d.kernel.cancelled,
        vec!["a2".to_string()],
        "main is not an agent"
    );
    let last = d.state.transcript.cells().last().unwrap();
    assert_eq!(last.kind, CellKind::Warning);
    assert_eq!(last.text, "[stopped agent Read the docs]");
}

#[test]
fn the_switcher_sits_under_the_footer() {
    let (mut d, _dir) = generating_with_agents();
    d.event(key(KeyCode::Down));
    let areas = view::layout(&d.state);
    assert_eq!(areas.status.height, 1 + 4);
    assert_eq!(areas.status.y, areas.menu.y + areas.menu.height);
    assert!(areas.status.y + areas.status.height <= d.state.height);
}
