mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::Phase;
use metacodes_tui::app::stopping;
use metacodes_tui::app::stopping::STUCK_AFTER;

const STUCK: &str = "user read my notes\ntool Read {\"file_path\":\"notes.txt\"}\nstuck\n";
const STOPPING: &str = "Stopping… Read has not responded yet";

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn ctrl(c: char) -> Event {
    Event::Key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::CONTROL))
}

fn stuck() -> Driver {
    let mut d = Driver::new(STUCK, 100, 30, Path::new("/work/project"));
    d.advance(3);
    assert!(d.state.is_generating());
    assert!(d.kernel.is_stuck());
    d
}

fn hint(d: &Driver) -> Option<String> {
    stopping::hint(&d.state)
}

fn later(d: &mut Driver, by: Duration) {
    d.state.clock += by;
}

fn typed(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(key(KeyCode::Enter));
}

#[test]
fn esc_shows_at_once_which_tool_has_not_stopped_and_keeps_what_is_typed() {
    let mut d = stuck();
    assert_eq!(hint(&d), None);
    d.event(key(KeyCode::Esc));
    assert_eq!(d.kernel.ignored_aborts, 1);
    assert_eq!(hint(&d).as_deref(), Some(STOPPING));
    let footer: String = metacodes_tui::view::footer_line(&d.state)
        .spans
        .iter()
        .map(|span| span.content.as_ref())
        .collect();
    assert!(footer.contains(STOPPING), "{footer}");
    d.event(key(KeyCode::Esc));
    assert_eq!(d.kernel.ignored_aborts, 1);
    typed(&mut d, "and then summarize");
    assert_eq!(d.state.composer.text(), "and then summarize");
    assert!(d.state.queued.is_empty());
    assert!(d.kernel.submitted.is_empty());
    assert!(d.state.is_generating());
    assert!(!d.quit);
}

#[test]
fn the_way_out_is_offered_only_once_the_reply_has_not_stopped_for_a_while() {
    let mut d = stuck();
    d.event(key(KeyCode::Esc));
    later(&mut d, STUCK_AFTER - Duration::from_millis(100));
    assert_eq!(hint(&d).as_deref(), Some(STOPPING));
    d.event(ctrl('c'));
    assert_eq!(hint(&d).as_deref(), Some(STOPPING));
    later(&mut d, Duration::from_millis(100));
    assert_eq!(
        hint(&d).as_deref(),
        Some("Stopping… Read has not responded yet · ctrl+c to quit")
    );
}

fn forced_out(press: &dyn Fn(&mut Driver), again: &str, typed_meanwhile: Option<&str>) {
    let mut d = stuck();
    press(&mut d);
    assert_eq!(d.kernel.ignored_aborts, 1);
    later(&mut d, Duration::from_secs(1));
    press(&mut d);
    assert!(!d.quit);
    assert_eq!(hint(&d).as_deref(), Some(STOPPING));
    later(&mut d, STUCK_AFTER);
    press(&mut d);
    assert!(!d.quit);
    assert_eq!(
        hint(&d),
        Some(format!("This turn is not saved yet. {again} to force quit"))
    );
    if let Some(text) = typed_meanwhile {
        d.event(Event::Paste(text.into()));
    }
    press(&mut d);
    assert!(d.quit);
    assert!(d.state.forced_exit);
    if let Some(text) = typed_meanwhile {
        assert_eq!(d.state.history.last().map(String::as_str), Some(text));
    }
}

#[test]
fn ctrl_c_cancels_then_warns_then_forces_the_exit() {
    forced_out(
        &|d| d.event(ctrl('c')),
        "Press Ctrl-C again",
        Some("half a thought"),
    );
}

#[test]
fn ctrl_d_cancels_then_warns_then_forces_the_exit() {
    forced_out(&|d| d.event(ctrl('d')), "Press Ctrl-D again", None);
}

#[test]
fn exit_typed_during_a_stuck_reply_cancels_then_warns_then_forces_the_exit() {
    let mut d = stuck();
    d.event(key(KeyCode::Esc));
    typed(&mut d, "/exit");
    assert!(!d.quit);
    assert_eq!(d.state.composer.text(), "");
    later(&mut d, STUCK_AFTER);
    typed(&mut d, "exit");
    assert_eq!(
        hint(&d).as_deref(),
        Some("This turn is not saved yet. Run /exit again to force quit")
    );
    typed(&mut d, "/exit");
    assert!(d.quit);
    assert!(d.state.forced_exit);
}

#[test]
fn a_second_exit_while_the_first_waits_for_the_reply_interrupts_it() {
    let mut d = stuck();
    typed(&mut d, "/exit");
    assert_eq!(d.kernel.ignored_aborts, 0);
    assert_eq!(
        hint(&d).as_deref(),
        Some("Exits after this reply. Run /exit again to stop it now.")
    );
    assert_eq!(d.state.queued.len(), 1);
    typed(&mut d, "exit");
    assert_eq!(d.kernel.ignored_aborts, 1);
    assert_eq!(hint(&d).as_deref(), Some(STOPPING));
    assert!(!d.quit);
}

#[test]
fn a_reply_that_stops_leaves_nothing_of_the_stopping_behind() {
    let mut d = Driver::new(
        "user q\nassistant partial\nstream more\n",
        100,
        30,
        Path::new("/work/project"),
    );
    d.advance(2);
    let now = d.state.clock;
    let fx = metacodes_tui::app::dispatch(&mut d.state, key(KeyCode::Esc), now);
    assert_eq!(fx, vec![Effect::Abort, Effect::RedrawNow]);
    assert_eq!(hint(&d).as_deref(), Some("Stopping…"));
    d.apply_effects(fx);
    d.drain();
    assert_eq!(d.state.phase, Phase::Input);
    assert_eq!(hint(&d), None);
    assert!(!d.state.forced_exit);
}
