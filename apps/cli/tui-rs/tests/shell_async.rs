mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::transcript::CellKind;

const CHAT: &str = "user hello there\nassistant first answer\nend\n";

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn ctrl(ch: char) -> Event {
    Event::Key(KeyEvent::new(KeyCode::Char(ch), KeyModifiers::CONTROL))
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

fn last_cell(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

fn held_shell(command: &str) -> Driver {
    let mut d = Driver::new(CHAT, 100, 30, Path::new("/work/project"));
    d.kernel.shell_held = true;
    send(&mut d, &format!("!{command}"));
    d
}

#[test]
fn the_screen_stays_live_while_a_shell_command_runs() {
    let mut d = held_shell("sleep 20");
    assert!(d.state.is_running_shell(), "{}", screen(&d));
    let s = screen(&d);
    assert!(s.contains("Running shell command…"), "{s}");
    assert!(s.contains("esc to interrupt"), "{s}");
    d.event(Event::Paste("typed while waiting".into()));
    assert!(screen(&d).contains("typed while waiting"), "{}", screen(&d));
    later(&mut d, 4_000);
    assert!(
        screen(&d).contains("Running shell command… (4s)"),
        "{}",
        screen(&d)
    );
    d.kernel.release_shell();
    d.event(Event::Tick);
    assert!(!d.state.is_generating(), "{}", screen(&d));
    assert_eq!(d.kernel.shell_finishes, 1);
    assert_eq!(
        last_cell(&d),
        (CellKind::CommandResult, "ran sleep 20".to_string())
    );
    assert!(
        !screen(&d).contains("Running shell command"),
        "{}",
        screen(&d)
    );
}

#[test]
fn escape_interrupts_a_running_shell_command() {
    let mut d = held_shell("sleep 20");
    assert!(d.state.is_running_shell(), "{}", screen(&d));
    d.event(key(KeyCode::Esc));
    assert_eq!(d.kernel.shell_aborts, 1);
    assert!(!d.state.is_generating(), "{}", screen(&d));
    assert_eq!(d.kernel.shell_finishes, 1);
    assert_eq!(
        last_cell(&d),
        (CellKind::CommandResult, "Interrupted".to_string())
    );
}

#[test]
fn ctrl_c_interrupts_a_running_shell_command_without_exiting() {
    let mut d = held_shell("sleep 20");
    assert!(d.state.is_running_shell(), "{}", screen(&d));
    d.event(ctrl('c'));
    assert!(!d.quit);
    assert_eq!(d.kernel.shell_aborts, 1);
    assert!(!d.state.is_generating(), "{}", screen(&d));
    assert_eq!(d.kernel.shell_finishes, 1);
    assert_eq!(
        last_cell(&d),
        (CellKind::CommandResult, "Interrupted".to_string())
    );
}

#[test]
fn held_commands_during_shell_are_cancelled_on_interrupt_while_plain_messages_run() {
    let mut d = held_shell("sleep 20");
    send(&mut d, "/clear");
    send(&mut d, "after shell");
    assert!(d.state.is_running_shell(), "{}", screen(&d));
    assert!(d.kernel.inputs.is_empty());
    d.event(key(KeyCode::Esc));
    assert_eq!(d.kernel.shell_aborts, 1);
    assert!(!d.state.is_generating(), "{}", screen(&d));
    assert!(screen(&d).contains("Interrupted"), "{}", screen(&d));
    assert!(
        screen(&d).contains("/clear was cancelled"),
        "{}",
        screen(&d)
    );
    d.event(Event::Tick);
    assert_eq!(d.kernel.inputs, vec!["after shell".to_string()]);
}
