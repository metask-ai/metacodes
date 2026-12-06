mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::commands::teamwork::PREVIEW_OFF;
use metacodes_tui::commands::teamwork::USAGE;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Slot;
use metacodes_tui::transcript::CellKind;

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn last(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

#[test]
fn teamwork_status_reads_the_run_and_a_new_run_needs_the_preview() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    send(&mut d, "/teamwork fix the flaky test");
    assert_eq!(last(&d), (CellKind::ResultDanger, PREVIEW_OFF.into()));
    send(&mut d, "/teamwork status");
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            format!("No teamwork run in this session. {USAGE}")
        )
    );

    d.kernel.json.insert(
        Slot::TeamworkSnapshot,
        Ok("{\"run_id\":\"run-1\",\"state\":\"running\"}\n".into()),
    );
    send(&mut d, "/teamwork status run-1");
    assert!(d.kernel.calls.contains(&Call::Json(
        Slot::TeamworkSnapshot,
        r#"{"run_id":"run-1"}"#.into()
    )));
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            r#"{"run_id":"run-1","state":"running"}"#.into()
        )
    );

    d.kernel.json.insert(
        Slot::TeamworkSnapshot,
        Err("InvalidArgument: invalid_run_id".into()),
    );
    send(&mut d, "/teamwork status Bad");
    assert_eq!(
        last(&d),
        (CellKind::ResultDanger, "Invalid run id: Bad".into())
    );
    d.kernel.json.insert(
        Slot::TeamworkSnapshot,
        Err("InvalidArgument: run_not_found".into()),
    );
    send(&mut d, "/teamwork status run-2");
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "/teamwork status run-2: InvalidArgument: run_not_found".into()
        )
    );

    d.event(Event::Paste("/te".into()));
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert!(!names.contains(&"/teamwork"), "{names:?}");
}
