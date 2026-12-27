mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::help::HelpDialog;
use metacodes_tui::commands;
use metacodes_tui::composer::complete::TABLE;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::Slot;
use metacodes_tui::transcript::CellKind;

const REMOVED: [&str; 4] = ["/theme", "/kg", "/cost", "/edit"];

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn notes(d: &Driver) -> Vec<String> {
    d.state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::WarnMark)
        .map(|c| c.text.clone())
        .collect()
}

#[test]
fn theme_kg_cost_and_edit_go_to_the_model_as_typed_with_a_note() {
    for line in [
        "/theme",
        "/theme light",
        "/theme mono",
        "/kg",
        "/kg plan",
        "/kg sync",
        "/cost",
        "/edit",
        "/edit 1 again",
    ] {
        let dir = tempfile::tempdir().unwrap();
        let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
        d.state.state_root = Some(dir.path().to_path_buf());
        send(&mut d, line);
        assert_eq!(d.kernel.inputs, vec![line.to_string()], "{line}");
        let head = line.split_whitespace().next().unwrap();
        let notes = notes(&d);
        assert_eq!(notes.len(), 1, "{line}: {notes:?}");
        assert!(
            notes[0].starts_with(&format!(
                "{head} is not a registered command or skill, so it was sent as a message."
            )),
            "{line}: {}",
            notes[0]
        );
        assert!(
            !d.kernel.calls.iter().any(|c| matches!(
                c,
                Call::Rewind(_) | Call::Json(Slot::KgStatus | Slot::KgPlan | Slot::KgSync, _)
            )),
            "{line}: {:?}",
            d.kernel.calls
        );
        assert!(!dir.path().join("config.json").exists(), "{line}");
        assert_eq!(
            commands::during_reply(line, |_| false),
            None,
            "{line} is plain text during a reply"
        );
    }
}

#[test]
fn the_menu_help_and_command_table_no_longer_list_them() {
    for name in REMOVED {
        assert!(TABLE.iter().all(|c| c.name != name), "{name}");
        assert!(commands::find(&name[1..]).is_none(), "{name}");
    }
    let help: Vec<&str> = HelpDialog::new(u64::MAX)
        .commands()
        .map(|c| c.name)
        .collect();
    for name in REMOVED {
        assert!(!help.contains(&name), "{name}: {help:?}");
    }
    assert!(help.contains(&"/retry"), "{help:?}");
    assert!(commands::find("retry").is_some());
}

#[test]
fn retry_still_asks_the_kernel_to_rerun_the_last_message() {
    let mut d = Driver::new(
        "user q\nassistant a\nend\n",
        100,
        30,
        Path::new("/work/project"),
    );
    d.advance(3);
    send(&mut d, "/retry");
    assert!(
        d.kernel.calls.contains(&Call::Retry),
        "{:?}",
        d.kernel.calls
    );
    assert!(notes(&d).is_empty(), "{:?}", notes(&d));
}

#[test]
fn the_budget_stop_names_the_tokens_this_session_used_not_a_price_of_its_own() {
    let mut d = Driver::new(
        "user q\nusage 1200 340\nend budget 1 0\n",
        100,
        30,
        Path::new("/work/project"),
    );
    d.state.info.model = "claude-sonnet-4-5".into();
    d.advance(3);
    let warning = d
        .state
        .transcript
        .cells()
        .iter()
        .rfind(|c| c.kind == CellKind::Warning)
        .map(|c| c.text.clone())
        .expect("a budget warning");
    assert_eq!(
        warning,
        "Cost budget reached after 1200 input and 340 output tokens this session; the turn stopped.\nType your next step to continue, or raise METACODES_COST_BUDGET."
    );
}

#[test]
fn the_budget_stop_counts_the_cache_tokens_this_session_used() {
    let mut d = Driver::new(
        "user q\nusage 1200 340\nend budget 1 0\n",
        100,
        30,
        Path::new("/work/project"),
    );
    d.state.info.model = "claude-sonnet-4-5".into();
    d.state.usage.cache_read_input_tokens = 5000;
    d.state.usage.cache_creation_input_tokens = 800;
    d.advance(3);
    let warning = d
        .state
        .transcript
        .cells()
        .iter()
        .rfind(|c| c.kind == CellKind::Warning)
        .map(|c| c.text.clone())
        .expect("a budget warning");
    assert_eq!(
        warning,
        "Cost budget reached after 1200 input, 340 output, 5000 cache-read and 800 cache-write tokens this session; the turn stopped.\nType your next step to continue, or raise METACODES_COST_BUDGET."
    );
}
