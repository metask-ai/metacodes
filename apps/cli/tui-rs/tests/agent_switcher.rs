mod common;

use std::time::Instant;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::AgentJob;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::agents::AgentSwitcher;
use metacodes_tui::app::agents::AgentView;

const AGENTS: &str = r#"event {"agent_lifecycle":{"spawned":{"id":"a1","agent_type":"Explore","desc":"Find the config","foreground":true}}}
event {"agent_lifecycle":{"spawned":{"id":"a2","agent_type":"Plan","desc":"Read the docs","foreground":true}}}"#;

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn job(id: &str, state: &str) -> AgentJob {
    AgentJob {
        id: id.into(),
        agent_type: "Explore".into(),
        desc: "desc".into(),
        state: state.into(),
        tool_calls: 0,
        tokens: 0,
        started: Instant::now(),
        ended: None,
    }
}

fn stops(fx: &[Effect]) -> bool {
    fx.iter().any(|e| matches!(e, Effect::StopAgent { .. }))
}

#[test]
fn page_down_to_the_end_turns_auto_follow_back_on() {
    let mut s = AgentSwitcher::default();
    s.page_down(20, 5);
    s.page_down(20, 5);
    assert!(s.at_bottom);
}

#[test]
fn x_on_a_finished_agent_stops_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 80, 30, dir.path());
    d.state.agents.push(job("a1", "done"));
    d.state.switcher = AgentSwitcher {
        view: AgentView::List,
        selection_active: true,
        sel: 1,
        ..Default::default()
    };
    let now = d.state.clock;
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::Key(KeyEvent::new(KeyCode::Char('x'), KeyModifiers::NONE)),
        now,
    );
    assert!(!stops(&fx), "a finished agent was reported stopped: {fx:?}");
}

#[test]
fn a_new_turn_closes_a_switcher_that_views_an_agent_it_removed() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 80, 30, dir.path());
    d.state.agents.push(job("a1", "done"));
    d.state.agents.push(job("a2", "running"));
    d.state.switcher = AgentSwitcher {
        view: AgentView::Viewing,
        selection_active: true,
        sel: 1,
        viewing_id: Some("a1".into()),
        ..Default::default()
    };
    metacodes_tui::app::submit(&mut d.state, "next".into());
    assert_eq!(d.state.switcher.view, AgentView::Closed);
}

#[test]
fn down_while_generating_focuses_the_first_agent_not_main() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("user go\n{AGENTS}\nassistant working\nend\n"),
        80,
        30,
        dir.path(),
    );
    d.advance(3);
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.switcher.view, AgentView::List);
    assert_eq!(d.state.switcher.sel, 1);
}

fn rows(lines: &[ratatui::text::Line<'_>]) -> Vec<String> {
    lines
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect()
}

#[test]
fn a_finished_agent_keeps_the_time_it_finished_at() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 80, 30, dir.path());
    let t0 = d.state.clock;
    let mut done = job("a1", "done");
    done.started = t0;
    done.ended = Some(t0 + std::time::Duration::from_secs(3));
    d.state.agents.push(done);
    d.state.clock = t0 + std::time::Duration::from_secs(10);
    d.state.switcher = AgentSwitcher {
        view: AgentView::List,
        selection_active: true,
        sel: 1,
        ..Default::default()
    };
    let lines = rows(&metacodes_tui::view::agents::switcher_lines(&d.state, 80));
    assert!(lines.iter().any(|l| l.ends_with("3s")), "{lines:#?}");
}
