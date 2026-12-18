mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::kernel::Call;

const TWO_TURNS: &str =
    "assistant step\nend\nawait-input\nassistant step\nend\nawait-input\nassistant step\nend\n";

fn driver(script: &str) -> Driver {
    Driver::new(script, 100, 30, Path::new("/work/project"))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn continuations(d: &Driver) -> usize {
    d.kernel
        .calls
        .iter()
        .filter(|c| **c == Call::GoalContinue)
        .count()
}

fn looping(script: &str) -> Driver {
    let mut d = driver(script);
    send(&mut d, "/goal set Ship");
    send(&mut d, "/goal run 3");
    assert!(d.state.is_generating());
    assert_eq!(continuations(&d), 1);
    assert_eq!(d.state.loop_remaining, Some(2));
    d
}

fn goal_turning(status: &str) -> String {
    format!(
        "assistant step\nevent {{\"goal_updated\":{{\"status\":\"{status}\"}}}}\nend\nawait-input\nassistant step\nend\n"
    )
}

#[test]
fn loop_continuation_stops_when_the_goal_is_paused_during_a_turn() {
    let mut d = looping(&goal_turning("paused"));
    d.advance(3);
    assert!(!d.state.is_generating());
    assert_eq!(d.state.goal_status.as_deref(), Some("paused"));
    assert_eq!(continuations(&d), 1);
    assert_eq!(d.state.loop_remaining, None);
}

#[test]
fn loop_continuation_stops_when_the_goal_completes_during_a_turn() {
    let mut d = looping(&goal_turning("complete"));
    d.advance(3);
    assert!(!d.state.is_generating());
    assert_eq!(d.state.goal_status.as_deref(), Some("complete"));
    assert_eq!(continuations(&d), 1);
    assert_eq!(d.state.loop_remaining, None);
}

#[test]
fn loop_continuation_gives_way_to_a_message_queued_during_a_turn() {
    let mut d = looping(TWO_TURNS);
    send(&mut d, "a question of mine");
    assert!(!d.state.queued.is_empty());
    d.advance(2);
    assert_eq!(continuations(&d), 1);
    assert_eq!(d.state.loop_remaining, None);
    assert!(d.state.is_generating());
    assert_eq!(
        d.kernel.inputs,
        vec![
            "<goal continuation>".to_string(),
            "a question of mine".to_string()
        ]
    );
}
