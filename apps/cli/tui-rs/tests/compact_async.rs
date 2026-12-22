mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::CompactOutcome;
use metacodes_tui::kernel::CompactReport;
use metacodes_tui::transcript::CellKind;

const CHAT: &str = "user hello there\nassistant first answer\nend\n";

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(key(KeyCode::Enter));
}

fn screen(d: &Driver) -> String {
    d.rows().join("\n")
}

fn later(d: &mut Driver, ms: u64) {
    let at = d.state.clock + Duration::from_millis(ms);
    d.state.clock = at;
    d.event(Event::Tick);
}

fn cells(d: &Driver) -> Vec<(CellKind, String)> {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| (c.kind, c.text.clone()))
        .collect()
}

fn compacted() -> CompactReport {
    CompactReport {
        outcome: CompactOutcome::Compacted,
        before_tokens: 120_000,
        after_tokens: 8_200,
        ..Default::default()
    }
}

fn held_compaction() -> Driver {
    let mut d = Driver::new(CHAT, 80, 24, Path::new("/work/project"));
    send(&mut d, "hello there");
    d.advance(3);
    assert!(!d.state.is_generating(), "{}", screen(&d));
    d.kernel.compact_report = Some(compacted());
    d.kernel.compact_held = true;
    send(&mut d, "/compact");
    assert!(d.kernel.calls.contains(&Call::Compact));
    d
}

#[test]
fn the_screen_stays_live_while_compaction_runs() {
    let mut d = held_compaction();
    assert!(d.state.is_compacting(), "{}", screen(&d));
    let s = screen(&d);
    assert!(s.contains("Compacting conversation…"), "{s}");
    assert!(s.contains("esc to interrupt"), "{s}");
    d.event(Event::Paste("typed while waiting".into()));
    assert!(screen(&d).contains("typed while waiting"), "{}", screen(&d));
    later(&mut d, 4_000);
    assert!(
        screen(&d).contains("Compacting conversation… (4s)"),
        "{}",
        screen(&d)
    );
    d.kernel.release_compact();
    d.event(Event::Tick);
    assert!(!d.state.is_generating(), "{}", screen(&d));
    assert_eq!(d.kernel.compact_finishes, 1);
    assert!(
        screen(&d).contains("Compacted the conversation: 120000 → 8200 context tokens."),
        "{}",
        screen(&d)
    );
    assert!(
        !screen(&d).contains("Compacting conversation"),
        "{}",
        screen(&d)
    );
}

#[test]
fn escape_cancels_compaction_and_keeps_the_transcript() {
    let mut d = held_compaction();
    let before = cells(&d);
    d.event(key(KeyCode::Esc));
    assert_eq!(d.kernel.compact_aborts, 1);
    assert!(!d.state.is_generating(), "{}", screen(&d));
    assert_eq!(d.kernel.compact_finishes, 1);
    let after = cells(&d);
    assert_eq!(after[..before.len()], before[..]);
    assert_eq!(
        after[before.len()..],
        [(
            CellKind::CommandResult,
            "Compaction was interrupted; nothing changed.".to_string()
        )]
    );
}

#[test]
fn input_typed_during_compaction_is_queued_and_sent_after_it() {
    let mut d = held_compaction();
    let sent = d.kernel.inputs.clone();
    send(&mut d, "next question");
    assert_eq!(d.kernel.inputs, sent);
    assert!(d.kernel.submitted.is_empty());
    assert!(screen(&d).contains("next question"), "{}", screen(&d));
    d.event(key(KeyCode::Tab));
    assert!(d.kernel.submitted.is_empty());
    d.kernel.release_compact();
    d.event(Event::Tick);
    assert_eq!(d.kernel.inputs[..sent.len()], sent[..]);
    assert_eq!(d.kernel.inputs[sent.len()..], ["next question".to_string()]);
    assert!(!d.state.is_compacting());
}

#[test]
fn clear_and_exit_wait_for_compaction_to_end() {
    let mut d = held_compaction();
    send(&mut d, "/clear");
    send(&mut d, "/exit");
    assert!(d.state.is_compacting(), "{}", screen(&d));
    assert!(!d.quit, "{}", screen(&d));
    assert!(!d.kernel.history.is_empty(), "{}", screen(&d));
    d.kernel.release_compact();
    d.event(Event::Tick);
    d.event(Event::Tick);
    assert_eq!(d.kernel.compact_finishes, 1);
    assert!(d.kernel.history.is_empty(), "{}", screen(&d));
    assert!(d.quit, "{}", screen(&d));
}

#[test]
fn a_failed_compaction_names_the_reason_and_keeps_the_history() {
    let mut d = held_compaction();
    d.kernel.compact_failure = Some("Provider error: HTTP 529 overloaded".into());
    let sent = d.kernel.inputs.clone();
    send(&mut d, "after the failure");
    let before = cells(&d);
    let history = d.kernel.history.clone();
    d.kernel.release_compact();
    d.event(Event::Tick);
    let after = cells(&d);
    assert_eq!(after[..before.len()], before[..]);
    assert!(
        after[before.len()..].contains(&(
            CellKind::ResultDanger,
            "/compact failed: Provider error: HTTP 529 overloaded".to_string()
        )),
        "{after:#?}"
    );
    assert_eq!(d.kernel.history[..history.len()], history[..]);
    assert_eq!(d.kernel.inputs[..sent.len()], sent[..]);
    assert_eq!(
        d.kernel.inputs[sent.len()..],
        ["after the failure".to_string()]
    );
}
