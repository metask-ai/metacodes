mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::commands::closest_command;
use metacodes_tui::commands::edit_distance;
use metacodes_tui::transcript::CellKind;

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn driver(script: &str) -> Driver {
    Driver::new(script, 80, 24, Path::new("/work/project"))
}

fn type_and_enter(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(key(KeyCode::Enter));
}

fn last(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

fn texts(d: &Driver, kind: CellKind) -> Vec<String> {
    d.state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == kind)
        .map(|c| c.text.clone())
        .collect()
}

#[test]
fn edit_distance_counts_a_transposition_as_one_and_ignores_case() {
    assert_eq!(edit_distance("hlep", "help"), Some(1));
    assert_eq!(edit_distance("CLEAR", "clear"), Some(0));
    assert_eq!(edit_distance("clr", "clear"), Some(2));
    assert_eq!(edit_distance(&"a".repeat(49), "a"), None);
}

#[test]
fn unknown_command_suggests_the_closest_name_within_two_edits() {
    assert_eq!(closest_command("/clera").as_deref(), Some("/clear"));
    assert_eq!(closest_command("/exti").as_deref(), Some("/exit"));
    assert_eq!(closest_command("/clear"), None);
    assert_eq!(closest_command("/x"), None);
    assert_eq!(closest_command("/zzzzzz"), None);

    let mut d = driver("");
    type_and_enter(&mut d, "/clera now");
    assert_eq!(
        last(&d),
        (
            CellKind::WarnMark,
            "Unknown command: /clera. Did you mean /clear?".into()
        )
    );
    let rows = d.rows();
    assert!(
        rows.iter()
            .any(|r| r == "⏺ Unknown command: /clera. Did you mean /clear?"),
        "{rows:#?}"
    );
    type_and_enter(&mut d, "/nothinglikeit");
    assert_eq!(
        last(&d),
        (CellKind::WarnMark, "Unknown command: /nothinglikeit".into())
    );
}

#[test]
fn a_message_typed_during_a_reply_is_handed_to_the_run_and_echoed_when_adopted() {
    let mut d = driver("user q\nassistant a\nadopt\nassistant b\nend\n");
    d.advance(2);
    type_and_enter(&mut d, "also check the tests");
    assert_eq!(d.state.queued.len(), 1);
    assert!(d.state.queued[0].sent);
    assert_eq!(d.state.queued[0].input_id, Some(1));
    assert_eq!(
        d.kernel.submitted,
        vec![(1, "also check the tests".to_string())]
    );
    assert!(texts(&d, CellKind::User) == vec!["q".to_string()]);

    d.advance(1);
    assert!(d.state.queued.is_empty());
    assert_eq!(
        texts(&d, CellKind::User),
        vec!["q".to_string(), "also check the tests".to_string()]
    );
    assert_eq!(d.state.history.last().unwrap(), "also check the tests");

    d.advance(2);
    assert!(!d.state.is_generating());
    assert_eq!(d.kernel.inputs, vec!["q".to_string()]);
}

#[test]
fn commands_and_shell_lines_wait_for_the_run_to_end_and_hold_later_messages() {
    let mut d = driver("user q\nassistant a\nadopt\nend\n");
    d.advance(2);
    type_and_enter(&mut d, "/cost");
    type_and_enter(&mut d, "after the command");
    assert!(d.state.queued.iter().all(|q| !q.sent));
    assert!(d.kernel.submitted.is_empty());
    d.advance(2);
    assert!(d.state.queued.is_empty());
    assert_eq!(
        texts(&d, CellKind::User).last().unwrap(),
        "/cost\n\nafter the command"
    );
}

#[test]
fn input_not_adopted_before_the_run_ends_becomes_the_next_run_joined_by_blank_lines() {
    let mut d = driver("user q\nassistant a\nend\n");
    d.advance(2);
    type_and_enter(&mut d, "one");
    type_and_enter(&mut d, "two");
    assert_eq!(d.kernel.submitted.len(), 2);
    d.advance(1);
    assert!(d.state.queued.is_empty());
    assert_eq!(d.kernel.inputs.last().unwrap(), "one\n\ntwo");
    assert_eq!(texts(&d, CellKind::User).last().unwrap(), "one\n\ntwo");
}

#[test]
fn steerable_matches_the_zig_intent_parser() {
    use metacodes_tui::app::steerable;
    assert!(steerable("fix it"));
    assert!(steerable("/"));
    assert!(steerable("   "));
    assert!(!steerable("/model x"));
    assert!(!steerable("!ls"));
    assert!(!steerable("exit"));
    assert!(!steerable(" ? "));
}

#[test]
fn history_file_round_trips_jsonl_reads_plain_lines_and_keeps_the_last_thousand() {
    use metacodes_tui::composer::history;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("nested").join("history");
    let entries = vec!["a".to_string(), "multi\nline \"quoted\"".to_string()];
    history::save(&path, &entries).unwrap();
    assert_eq!(
        std::fs::read_to_string(&path).unwrap(),
        "\"a\"\n\"multi\\nline \\\"quoted\\\"\"\n"
    );
    assert_eq!(history::load(&path), entries);

    std::fs::write(&path, "legacy\n\n\"x\"\n\"x\"\n  spaced  \r\n").unwrap();
    assert_eq!(history::load(&path), vec!["legacy", "x", "spaced"]);

    let many: String = (0..1005).map(|i| format!("\"{i}\"\n")).collect();
    std::fs::write(&path, many).unwrap();
    let loaded = history::load(&path);
    assert_eq!(loaded.len(), 1000);
    assert_eq!(loaded[0], "5");
    assert_eq!(
        history::load(&dir.path().join("missing")),
        Vec::<String>::new()
    );
}

fn project() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir(dir.path().join("src")).unwrap();
    std::fs::write(dir.path().join("Cargo.toml"), "").unwrap();
    std::fs::write(dir.path().join("Cargo.lock"), "").unwrap();
    dir
}

fn typed(d: &mut Driver, text: &str) {
    for ch in text.chars() {
        d.event(key(KeyCode::Char(ch)));
        d.state.clock += std::time::Duration::from_millis(40);
        d.event(Event::Tick);
    }
}

fn menu_rows(d: &Driver) -> Vec<String> {
    let rows = d.rows();
    let bottom = rows.len() - 1;
    let mut rule = bottom;
    while rule > 0 && !rows[rule].starts_with("──") {
        rule -= 1;
    }
    rows[rule + 1..bottom].to_vec()
}

#[test]
fn slash_opens_the_command_menu_with_zig_names_hints_and_descriptions() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "/");
    let rows = menu_rows(&d);
    assert_eq!(rows.len(), 10);
    assert_eq!(rows[0], "  /add-dir <path>   Add a working directory");
    assert_eq!(rows[1], "  /agents           List available subagents");
    assert!(rows.iter().all(|r| !r.contains("/alias")));
    for _ in 0..11 {
        d.event(key(KeyCode::Down));
    }
    let rows = menu_rows(&d);
    assert!(rows[0].starts_with("  /btw"), "{rows:#?}");
    assert!(rows[9].starts_with("  /exit"), "{rows:#?}");
}

#[test]
fn slash_menu_matches_prefix_first_then_substring() {
    let names = |line: &str| -> Vec<&str> {
        metacodes_tui::composer::complete::slash_matches(line)
            .iter()
            .map(|c| c.name)
            .collect()
    };
    assert_eq!(names("/co"), vec!["/commit", "/compact", "/cost"]);
    assert_eq!(names("/config"), vec!["/config"]);
    assert_eq!(names("/ode"), vec!["/mode", "/model", "/models"]);
    assert_eq!(names("/x y"), Vec::<&str>::new());
    assert_eq!(names("/zzz"), Vec::<&str>::new());
}

#[test]
fn arrows_move_the_highlight_and_enter_runs_the_selected_command() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "/co");
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.menu_sel, 2);
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.menu_sel, 0);
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.menu_sel, 2);
    d.event(key(KeyCode::Enter));
    assert_eq!(texts(&d, CellKind::User).last().unwrap(), "/cost");
    assert!(d.state.composer.is_empty());
    assert_eq!(d.state.history.last().unwrap(), "/cost");
}

#[test]
fn tab_in_the_menu_fills_the_name_and_a_command_with_arguments_waits_for_them() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "/he");
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.composer.text(), "/help");
    d.state.composer.set_text("");
    typed(&mut d, "/add");
    d.event(key(KeyCode::Enter));
    assert_eq!(d.state.composer.text(), "/add-dir ");
    assert!(menu_rows(&d).is_empty());
    assert!(texts(&d, CellKind::User).is_empty());
}

#[test]
fn esc_closes_the_menu_keeps_the_draft_and_the_next_edit_reopens_it() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "/co");
    d.event(key(KeyCode::Esc));
    assert!(menu_rows(&d).is_empty());
    assert_eq!(d.state.composer.text(), "/co");
    assert!(d.state.above_box_notice().is_none());
    d.event(key(KeyCode::Enter));
    assert_eq!(
        last(&d),
        (CellKind::WarnMark, "Unknown command: /co".into())
    );
    typed(&mut d, "/co");
    d.event(key(KeyCode::Esc));
    typed(&mut d, "s");
    assert_eq!(menu_rows(&d).len(), 1);
}

#[test]
fn tab_completes_paths_to_the_common_prefix_and_lists_the_candidates() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "open Car");
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.composer.text(), "open Cargo.");
    assert_eq!(
        last(&d),
        (CellKind::Notice, "  Cargo.lock  Cargo.toml".into())
    );
    d.state.composer.set_text("");
    typed(&mut d, "see sr");
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.composer.text(), "see src/");
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.composer.text(), "see src/");
}

#[test]
fn at_opens_the_file_menu_and_enter_inserts_the_selected_path() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "look at @Car");
    assert_eq!(menu_rows(&d), vec!["  + Cargo.lock", "  + Cargo.toml"]);
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    assert_eq!(d.state.composer.text(), "look at @Cargo.toml");
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(menu_rows(&d).is_empty() || menu_rows(&d) == vec!["  + Cargo.toml"]);
}

#[test]
fn menus_stay_shut_while_a_reply_streams_and_tab_is_swallowed() {
    let dir = project();
    let mut d = Driver::new("user q\nassistant a\n", 80, 24, dir.path());
    d.advance(2);
    typed(&mut d, "/co");
    assert!(menu_rows(&d).is_empty());
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.composer.text(), "/co");
}

#[test]
fn unknown_command_suggestions_cover_the_whole_zig_table() {
    assert_eq!(closest_command("/hlep").as_deref(), Some("/help"));
    assert_eq!(closest_command("/modle").as_deref(), Some("/mode"));
    assert_eq!(closest_command("/alais"), None);
}
