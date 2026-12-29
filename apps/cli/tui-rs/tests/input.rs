mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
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
    assert_eq!(closest_command("/clera", 0).as_deref(), Some("/clear"));
    assert_eq!(closest_command("/exti", 0).as_deref(), Some("/exit"));
    assert_eq!(closest_command("/clear", 0), None);
    assert_eq!(closest_command("/x", 0), None);
    assert_eq!(closest_command("/zzzzzz", 0), None);

    let mut d = driver("");
    type_and_enter(&mut d, "/clera now");
    type_and_enter(&mut d, "/nothinglikeit");
    assert_eq!(
        texts(&d, CellKind::WarnMark),
        vec![
            "/clera is not a registered command or skill, so it was sent as a message. Did you mean /clear?".to_string(),
            "/nothinglikeit is not a registered command or skill, so it was sent as a message.".to_string(),
        ]
    );
    let rows = d.rows();
    assert!(
        rows.iter()
            .any(|r| r.starts_with("⏺ /clera is not a registered command or skill")),
        "{rows:#?}"
    );
    assert_eq!(
        d.kernel.inputs,
        vec!["/clera now".to_string(), "/nothinglikeit".to_string()]
    );
}

#[test]
fn a_message_typed_during_a_reply_is_handed_to_the_run_and_echoed_when_adopted() {
    let mut d = driver("user q\nassistant a\nadopt\nassistant b\nend\n");
    d.advance(2);
    type_and_enter(&mut d, "also check the tests");
    assert_eq!(d.state.queued.len(), 1);
    assert!(!d.state.queued[0].sent);
    assert_eq!(d.state.queued[0].input_id, None);
    assert!(d.kernel.submitted.is_empty());
    assert_eq!(d.state.history.last().unwrap(), "also check the tests");
    assert!(texts(&d, CellKind::User) == vec!["q".to_string()]);

    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::CONTROL,
    )));
    assert!(d.state.queued[0].sent);
    assert_eq!(d.state.queued[0].input_id, Some(1));
    assert_eq!(
        d.kernel.submitted,
        vec![(1, "also check the tests".to_string())]
    );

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
fn shell_lines_wait_for_the_run_to_end_run_alone_and_hold_later_messages() {
    let mut d = driver("user q\nassistant a\nadopt\nend\n");
    d.advance(2);
    type_and_enter(&mut d, "!ls");
    type_and_enter(&mut d, "after the command");
    assert!(d.state.queued.iter().all(|q| !q.sent));
    assert!(d.kernel.submitted.is_empty());
    d.advance(2);
    assert_eq!(d.kernel.shell, vec!["ls".to_string()]);
    assert_eq!(texts(&d, CellKind::User).last().unwrap(), "!ls");
    d.event(Event::Tick);
    assert!(d.state.queued.is_empty());
    assert_eq!(
        texts(&d, CellKind::User).last().unwrap(),
        "after the command"
    );
    assert_eq!(d.kernel.inputs.last().unwrap(), "after the command");
}

#[test]
fn input_not_adopted_before_the_run_ends_becomes_the_next_run_joined_by_blank_lines() {
    let mut d = driver("user q\nassistant a\nend\n");
    d.advance(2);
    type_and_enter(&mut d, "one");
    type_and_enter(&mut d, "two");
    assert!(d.kernel.submitted.is_empty());
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::CONTROL,
    )));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::CONTROL,
    )));
    assert_eq!(d.kernel.submitted.len(), 2);
    d.advance(1);
    assert!(d.state.queued.is_empty());
    assert_eq!(d.kernel.inputs.last().unwrap(), "one\n\ntwo");
    assert_eq!(texts(&d, CellKind::User).last().unwrap(), "one\n\ntwo");
    assert_eq!(
        d.state.history,
        vec!["q".to_string(), "one".to_string(), "two".to_string()]
    );
}

#[test]
fn steerable_holds_back_only_registered_commands_and_skills() {
    use metacodes_tui::app::steerable;
    let registered = |name: &str| name == "model" || name == "部署";
    assert!(steerable("fix it", registered));
    assert!(steerable("/", registered));
    assert!(steerable("   ", registered));
    assert!(!steerable("/model x", registered));
    assert!(!steerable("/部署 prod", registered));
    assert!(steerable("/modle x", registered));
    assert!(steerable(CHINESE_LINE, registered));
    assert!(!steerable("!ls", registered));
    assert!(!steerable("exit", registered));
    assert!(!steerable(" ? ", registered));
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
    let updated = vec!["replaced".to_string()];
    history::save(&path, &updated).unwrap();
    assert_eq!(history::load(&path), updated);
    let names: Vec<String> = std::fs::read_dir(path.parent().unwrap())
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    assert_eq!(names, vec!["history".to_string()]);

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

#[test]
fn history_load_skips_invalid_utf8_lines_and_keeps_valid_ones() {
    use metacodes_tui::composer::history;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("history");
    let raw = b"\"first\"\n\xff\xfe\"broken\"\n\"second\"\nplain \x80 bad\n\"third\"\n";
    std::fs::write(&path, raw).unwrap();
    assert_eq!(
        history::load(&path),
        vec![
            "first".to_string(),
            "second".to_string(),
            "third".to_string()
        ]
    );
}

#[test]
fn history_merge_and_save_preserves_other_sessions_entries_and_caps_at_max() {
    use metacodes_tui::composer::history;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("history");
    let initial = vec!["base".to_string()];
    history::save(&path, &initial).unwrap();

    let session_a = vec!["base".to_string(), "from-a".to_string()];
    let session_b = vec!["base".to_string(), "from-b".to_string()];
    history::merge_and_save(&path, history::added_since(&initial, &session_a)).unwrap();
    history::merge_and_save(&path, history::added_since(&initial, &session_b)).unwrap();
    assert_eq!(
        history::load(&path),
        vec![
            "base".to_string(),
            "from-a".to_string(),
            "from-b".to_string()
        ]
    );

    let shifted_prev: Vec<String> = (0..1000).map(|i| i.to_string()).collect();
    let shifted_curr: Vec<String> = (1..=1000).map(|i| i.to_string()).collect();
    assert_eq!(
        history::added_since(&shifted_prev, &shifted_curr),
        &["1000".to_string()]
    );
}

#[cfg(unix)]
#[test]
fn history_save_follows_symlinks_and_keeps_owner_only_permissions() {
    use metacodes_tui::composer::history;
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let target_dir = dir.path().join("real");
    std::fs::create_dir(&target_dir).unwrap();
    let target = target_dir.join("history-target");
    let link = dir.path().join("history");
    std::os::unix::fs::symlink(&target, &link).unwrap();

    history::save(&link, &["dangling".to_string()]).unwrap();
    assert!(
        std::fs::symlink_metadata(&link)
            .unwrap()
            .file_type()
            .is_symlink()
    );
    assert_eq!(history::load(&target), vec!["dangling".to_string()]);
    assert_eq!(
        std::fs::metadata(&target).unwrap().permissions().mode() & 0o777,
        0o600
    );

    let chain = dir.path().join("history-chain");
    std::os::unix::fs::symlink(&link, &chain).unwrap();
    history::merge_and_save(&chain, &["chained".to_string()]).unwrap();
    assert!(
        std::fs::symlink_metadata(&chain)
            .unwrap()
            .file_type()
            .is_symlink()
    );
    assert!(
        std::fs::symlink_metadata(&link)
            .unwrap()
            .file_type()
            .is_symlink()
    );
    assert_eq!(
        history::load(&target),
        vec!["dangling".to_string(), "chained".to_string()]
    );

    let loop_a = dir.path().join("loop-a");
    let loop_b = dir.path().join("loop-b");
    std::os::unix::fs::symlink(&loop_b, &loop_a).unwrap();
    std::os::unix::fs::symlink(&loop_a, &loop_b).unwrap();
    let err = history::save(&loop_a, &["x".to_string()]).unwrap_err();
    assert_eq!(err.kind(), std::io::ErrorKind::InvalidData);
    assert!(history::should_stop_retrying(&err));
}

#[test]
fn history_save_refuses_readonly_file_and_marks_error_non_retryable() {
    use metacodes_tui::composer::history;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("history");
    history::save(&path, &["kept".to_string()]).unwrap();
    let mut perms = std::fs::metadata(&path).unwrap().permissions();
    perms.set_readonly(true);
    std::fs::set_permissions(&path, perms).unwrap();

    let err = history::merge_and_save(&path, &["new".to_string()]).unwrap_err();
    assert_eq!(err.kind(), std::io::ErrorKind::PermissionDenied);
    assert!(history::should_stop_retrying(&err));
    assert_eq!(history::load(&path), vec!["kept".to_string()]);
    let mut perms = std::fs::metadata(&path).unwrap().permissions();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        perms.set_mode(0o600);
    }
    #[cfg(not(unix))]
    #[allow(clippy::permissions_set_readonly_false)]
    perms.set_readonly(false);
    std::fs::set_permissions(&path, perms).unwrap();
}

#[test]
fn history_merge_and_save_readonly_does_not_create_lock_file() {
    use metacodes_tui::composer::history;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("history");
    history::save(&path, &["kept".to_string()]).unwrap();
    let mut perms = std::fs::metadata(&path).unwrap().permissions();
    perms.set_readonly(true);
    std::fs::set_permissions(&path, perms).unwrap();

    let err = history::merge_and_save(&path, &["new".to_string()]).unwrap_err();
    assert_eq!(err.kind(), std::io::ErrorKind::PermissionDenied);
    assert!(!dir.path().join(".history.lock").exists());

    let mut perms = std::fs::metadata(&path).unwrap().permissions();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        perms.set_mode(0o600);
    }
    #[cfg(not(unix))]
    #[allow(clippy::permissions_set_readonly_false)]
    perms.set_readonly(false);
    std::fs::set_permissions(&path, perms).unwrap();
}

#[test]
fn history_merge_and_save_times_out_promptly_when_locked_and_retries_later() {
    use metacodes_tui::composer::history;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("history");
    history::save(&path, &["base".to_string()]).unwrap();

    let lock_path = dir.path().join(".history.lock");
    let lock_file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(&lock_path)
        .unwrap();
    lock_file.lock().unwrap();

    let start = std::time::Instant::now();
    let err = history::merge_and_save(&path, &["pending".to_string()]).unwrap_err();
    let elapsed = start.elapsed();
    assert_eq!(err.kind(), std::io::ErrorKind::WouldBlock);
    assert!(!history::should_stop_retrying(&err));
    assert!(elapsed < std::time::Duration::from_secs(2));
    assert_eq!(history::load(&path), vec!["base".to_string()]);

    drop(lock_file);
    history::merge_and_save(&path, &["pending".to_string()]).unwrap();
    assert_eq!(
        history::load(&path),
        vec!["base".to_string(), "pending".to_string()]
    );
}

#[test]
fn history_merge_and_save_proceeds_unlocked_when_locking_is_unsupported() {
    use metacodes_tui::composer::history;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("history");
    history::save(&path, &["existing".to_string()]).unwrap();

    history::merge_and_save_with_lock_fn(&path, &["added".to_string()], || {
        Err(std::fs::TryLockError::Error(std::io::Error::from(
            std::io::ErrorKind::Unsupported,
        )))
    })
    .unwrap();
    assert_eq!(
        history::load(&path),
        vec!["existing".to_string(), "added".to_string()]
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
    assert_eq!(rows[0], "  /add-dir <path>  Add a working directory");
    assert_eq!(rows[1], "  /agents          List available subagents");
    assert!(rows.iter().all(|r| !r.contains("/alias")));
    for _ in 0..11 {
        d.event(key(KeyCode::Down));
    }
    let rows = menu_rows(&d);
    assert!(rows[0].starts_with("  /bug"), "{rows:#?}");
    assert!(rows[9].starts_with("  /hooks"), "{rows:#?}");
}

#[test]
fn slash_menu_matches_prefix_first_then_substring() {
    let names = |line: &str| -> Vec<&str> {
        metacodes_tui::composer::complete::slash_matches(line)
            .iter()
            .map(|c| c.name)
            .collect()
    };
    assert_eq!(names("/co"), vec!["/commit", "/compact"]);
    assert_eq!(names("/config"), Vec::<&str>::new());
    assert_eq!(names("/ode"), vec!["/mode", "/model"]);
    assert_eq!(names("/x y"), Vec::<&str>::new());
    assert_eq!(names("/zzz"), Vec::<&str>::new());
}

#[test]
fn arrows_move_the_highlight_and_enter_runs_the_selected_command() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "/m");
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert_eq!(&names[..4], ["/mcp", "/memory", "/mode", "/model"]);
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.menu_sel, 2);
    for _ in 2..names.len() {
        d.event(key(KeyCode::Down));
    }
    assert_eq!(d.state.menu_sel, 0);
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.menu_sel, names.len() - 1);
    for _ in 0..names.len() - 1 {
        d.event(key(KeyCode::Up));
    }
    assert_eq!(d.state.menu_sel, 0);
    d.event(key(KeyCode::Enter));
    assert_eq!(texts(&d, CellKind::User).last().unwrap(), "/mcp");
    assert!(d.state.composer.is_empty());
    assert_eq!(d.state.history.last().unwrap(), "/mcp");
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
fn optional_arg_commands_add_a_space_on_tab_and_run_bare_on_enter() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "/mo");
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.composer.text(), "/mode ");
    let rows = menu_rows(&d);
    assert_eq!(rows.len(), 10, "{rows:?}");
    assert_eq!(rows.iter().filter(|r| !r.is_empty()).count(), 5, "{rows:?}");
    assert!(texts(&d, CellKind::User).is_empty());

    d.state.composer.set_text("");
    typed(&mut d, "/mo");
    d.event(key(KeyCode::Enter));
    assert!(d.state.composer.is_empty());
    assert_eq!(texts(&d, CellKind::User).last().unwrap(), "/mode");

    typed(&mut d, "/mem");
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.composer.text(), "/memory ");
    assert!(menu_rows(&d).is_empty());

    d.state.composer.set_text("");
    typed(&mut d, "/mem");
    d.event(key(KeyCode::Enter));
    assert!(d.state.composer.is_empty());
    assert_eq!(texts(&d, CellKind::User).last().unwrap(), "/memory");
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
        texts(&d, CellKind::WarnMark),
        vec!["/co is not a registered command or skill, so it was sent as a message.".to_string()]
    );
    assert_eq!(d.kernel.inputs, vec!["/co".to_string()]);
    typed(&mut d, "/co");
    d.event(key(KeyCode::Esc));
    typed(&mut d, "mm");
    let rows = menu_rows(&d);
    assert!(rows[0].starts_with("  /commit "), "{rows:#?}");
    assert!(rows[1..].iter().all(|r| r.is_empty()), "{rows:#?}");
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
    assert_eq!(menu_rows(&d), vec!["  + Cargo.lock", "  + Cargo.toml", ""]);
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    assert_eq!(d.state.composer.text(), "look at @Cargo.toml");
    assert!(texts(&d, CellKind::User).is_empty());
    assert_eq!(menu_rows(&d), vec!["  + Cargo.toml", "", ""]);
}

#[test]
fn menus_open_while_a_reply_streams_and_tab_completes() {
    let dir = project();
    let mut d = Driver::new("user q\nassistant a\n", 80, 24, dir.path());
    d.advance(2);
    typed(&mut d, "/co");
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert_eq!(names, vec!["/commit", "/compact"]);
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.composer.text(), "/commit");
}

#[test]
fn unknown_command_suggestions_cover_the_whole_zig_table() {
    assert_eq!(closest_command("/hlep", 0).as_deref(), Some("/help"));
    assert_eq!(closest_command("/modle", 0).as_deref(), Some("/model"));
    assert_eq!(closest_command("/mdoe", 0).as_deref(), Some("/mode"));
    assert_eq!(closest_command("/alais", 0), None);
}

#[test]
fn question_mark_on_an_empty_prompt_toggles_the_shortcut_panel_in_the_footer() {
    let mut d = driver("");
    d.event(key(KeyCode::Char('?')));
    assert!(d.state.help_open);
    assert!(d.state.composer.is_empty());
    let rows = d.rows();
    let panel = &rows[rows.len() - 7..];
    assert_eq!(
        panel[0],
        format!("  {:<31}\\ + return for newline", "! for shell mode")
    );
    assert_eq!(
        panel[5],
        format!(
            "  {:<31}pgup / pgdn to scroll conversation",
            "ctrl + o to choose a model"
        )
    );
    assert_eq!(panel[6], "  ctrl + t to toggle tasks".to_string());
    assert!(rows.iter().all(|row| !row.contains("ctrl + b")));
    assert!(
        rows.iter()
            .any(|row| row.contains("/transcript for full transcript"))
    );
    assert!(rows.iter().all(|row| !row.contains("ctrl + x ctrl + o")));
    d.event(key(KeyCode::Esc));
    assert!(!d.state.help_open);
    assert!(d.state.composer.is_empty());
    d.event(key(KeyCode::Char('?')));
    d.event(key(KeyCode::Char('?')));
    assert!(!d.state.help_open);
    d.event(key(KeyCode::Char('?')));
    typed(&mut d, "x");
    assert!(!d.state.help_open);
    assert_eq!(d.state.composer.text(), "x");
    typed(&mut d, "?");
    assert_eq!(d.state.composer.text(), "x?");
    assert!(!d.state.help_open);
}

#[test]
fn shortcut_grid_uses_three_columns_when_wide_enough() {
    use metacodes_tui::term::newline::Newline;
    use metacodes_tui::view::shortcut_columns;
    let unknown = Newline::UNKNOWN;
    assert_eq!(shortcut_columns(unknown, 80), 2);
    assert_eq!(shortcut_columns(unknown, 95), 3);
    assert_eq!(shortcut_columns(unknown, 94), 2);
    assert_eq!(shortcut_columns(unknown, 67), 2);
    assert_eq!(shortcut_columns(unknown, 66), 1);
    assert_eq!(shortcut_columns(Newline::ShiftEnter, 99), 3);
    assert_eq!(shortcut_columns(Newline::ShiftEnter, 98), 2);
    assert_eq!(shortcut_columns(Newline::ShiftEnter, 67), 2);
    assert_eq!(shortcut_columns(Newline::ShiftEnter, 66), 1);
}

#[test]
fn the_shortcut_panel_names_the_newline_key_of_this_session() {
    use metacodes_tui::term::newline::Newline;
    let newline_row = |handed: &str| {
        let mut d = driver("");
        d.state.newline.handed = Newline::parse(handed);
        d.event(key(KeyCode::Char('?')));
        let rows = d.rows();
        rows[rows.len() - 7].clone()
    };
    assert_eq!(
        newline_row("ctrl-j:setup-available"),
        format!("  {:<31}ctrl + j or \\ + ⏎ for newline", "! for shell mode")
    );
    assert_eq!(
        newline_row("shift-enter"),
        format!(
            "  {:<31}shift + ⏎ or \\ + ⏎ for newline",
            "! for shell mode"
        )
    );
    assert_eq!(
        newline_row("backslash"),
        format!("  {:<31}\\ + return for newline", "! for shell mode")
    );
}

#[test]
fn a_question_mark_line_prints_the_shortcut_report() {
    let mut d = driver("");
    type_and_enter(&mut d, "?");
    let (kind, text) = last(&d);
    assert_eq!(kind, CellKind::CommandResult);
    assert_eq!(text.lines().count(), 7);
    assert!(text.starts_with("  ! for shell mode"));
}

#[test]
fn killing_text_shows_the_ctrl_y_hint_until_the_next_typed_character() {
    let mut d = driver("");
    typed(&mut d, "hello world");
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('w'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(d.state.composer.text(), "hello ");
    assert_eq!(d.notice().as_deref(), Some("Ctrl+Y to paste deleted text"));
    let rows = d.rows();
    assert!(
        rows.iter()
            .any(|r| r.ends_with("Ctrl+Y to paste deleted text") && r.starts_with(' '))
    );
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('y'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(d.state.composer.text(), "hello world");
    assert!(!d.state.paste_hint);
    assert_eq!(d.notice(), None);
    assert!(
        !d.rows()
            .iter()
            .any(|r| r.contains("Ctrl+Y to paste deleted text"))
    );
    typed(&mut d, "!");
    assert_eq!(d.state.above_box_notice(), None);
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('u'),
        KeyModifiers::CONTROL,
    )));
    assert!(d.state.paste_hint);
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('u'),
        KeyModifiers::CONTROL,
    )));
    assert!(d.state.paste_hint);
    let mut e = driver("");
    e.event(Event::Key(KeyEvent::new(
        KeyCode::Char('k'),
        KeyModifiers::CONTROL,
    )));
    assert!(!e.state.paste_hint);
}

#[test]
fn ctrl_r_searches_history_newest_first_and_enter_takes_the_match() {
    let mut d = driver("");
    d.state.history = vec!["git status".into(), "cargo test".into(), "git log".into()];
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(d.rows().last().unwrap(), "(reverse-search)`':");
    typed(&mut d, "git");
    assert_eq!(d.rows().last().unwrap(), "(reverse-search)`git': git log");
    typed(&mut d, " s");
    assert_eq!(
        d.rows().last().unwrap(),
        "(reverse-search)`git s': git status"
    );
    d.event(key(KeyCode::Backspace));
    d.event(key(KeyCode::Backspace));
    typed(&mut d, "zz");
    assert_eq!(d.rows().last().unwrap(), "(reverse-search)`gitzz':");
    d.event(key(KeyCode::Backspace));
    d.event(key(KeyCode::Backspace));
    d.event(key(KeyCode::Enter));
    assert!(d.state.search.is_none());
    assert_eq!(d.state.composer.text(), "git log");
    assert_eq!(d.rows().last().unwrap().split("  ").next().unwrap(), "");
}

#[test]
fn esc_arrows_and_ctrl_c_cancel_the_search_and_keep_the_draft() {
    for cancel in [
        key(KeyCode::Esc),
        key(KeyCode::Up),
        key(KeyCode::Left),
        Event::Key(KeyEvent::new(KeyCode::Char('c'), KeyModifiers::CONTROL)),
        Event::Key(KeyEvent::new(KeyCode::Char('b'), KeyModifiers::ALT)),
    ] {
        let mut d = driver("");
        d.state.history = vec!["cargo test".into()];
        typed(&mut d, "draft");
        d.event(Event::Key(KeyEvent::new(
            KeyCode::Char('r'),
            KeyModifiers::CONTROL,
        )));
        typed(&mut d, "car");
        d.event(cancel);
        assert!(d.state.search.is_none());
        assert_eq!(d.state.composer.text(), "draft");
        assert!(!d.quit);
    }
}

#[test]
fn a_large_paste_is_stored_under_the_state_root_and_sent_expanded() {
    let root = tempfile::tempdir().unwrap();
    let mut d = driver("");
    d.state.state_root = Some(root.path().to_path_buf());
    d.event(Event::Paste("a\nb\nc".into()));
    assert_eq!(d.state.composer.text(), "a\nb\nc");
    d.state.composer.set_text("");
    d.event(Event::Paste("one\ntwo\nthree\nfour".into()));
    assert_eq!(d.state.composer.text(), "[Pasted text #1 +3 lines]");
    assert_eq!(
        std::fs::read_to_string(root.path().join("pastes/1.txt")).unwrap(),
        "one\ntwo\nthree\nfour"
    );
    assert!(!d.rows().last().unwrap().contains("paste again"));
    typed(&mut d, " please");
    d.event(key(KeyCode::Enter));
    assert_eq!(
        texts(&d, CellKind::User),
        vec!["[Pasted text #1 +3 lines] please".to_string()]
    );
    assert_eq!(
        d.kernel.inputs.last().unwrap(),
        "one\ntwo\nthree\nfour please"
    );
    assert_eq!(
        d.state.history.last().unwrap(),
        "[Pasted text #1 +3 lines] please"
    );

    std::fs::write(root.path().join("pastes/7.txt"), "x").unwrap();
    d.event(Event::Paste("y".repeat(1601)));
    assert_eq!(d.state.composer.text(), "[Pasted text #8 +0 lines]");
}

#[test]
fn without_a_state_root_a_large_paste_stays_inline_and_missing_files_keep_the_placeholder() {
    use metacodes_tui::composer::paste;
    let mut d = driver("");
    d.event(Event::Paste("1\n2\n3\n4".into()));
    assert_eq!(d.state.composer.text(), "1\n2\n3\n4");
    let root = tempfile::tempdir().unwrap();
    assert_eq!(
        paste::expand(
            Some(root.path()),
            "see [Pasted text #9 +3 lines] and [Pasted text #x",
            &[]
        ),
        "see [Pasted text #9 +3 lines] and [Pasted text #x"
    );
    assert_eq!(
        paste::expand(None, "[Pasted text #1 +3 lines]", &[]),
        "[Pasted text #1 +3 lines]"
    );
}

fn input_row(d: &Driver) -> String {
    let rows = d.rows();
    let mut i = rows.len() - 1;
    while !rows[i].starts_with("──") {
        i -= 1;
    }
    let mut top = i - 1;
    while !rows[top].starts_with("──") {
        top -= 1;
    }
    rows[top + 1].clone()
}

#[test]
fn bang_on_an_empty_prompt_switches_to_shell_mode_and_backspace_leaves_it() {
    let mut d = driver("");
    assert_eq!(input_row(&d), "❯ Try \"fix typecheck errors\"");
    typed(&mut d, "!");
    assert!(d.state.shell_mode);
    assert!(d.state.composer.is_empty());
    assert_eq!(input_row(&d), "! Try \"fix lint errors\"");
    let rows = d.rows();
    let prompt_row = rows.iter().position(|r| r.starts_with("! Try")).unwrap();
    let mut term = ratatui::Terminal::new(ratatui::backend::TestBackend::new(80, 24)).unwrap();
    term.draw(|f| metacodes_tui::view::render(&d.state, f))
        .unwrap();
    let cell = &term.backend().buffer()[(0, prompt_row as u16)];
    assert_eq!(cell.fg, metacodes_tui::view::theme::warn().fg.unwrap());
    typed(&mut d, "ls -la");
    assert_eq!(input_row(&d), "! ls -la");
    assert_eq!(d.rows().last().unwrap().split("  ").next().unwrap(), "");
    for _ in 0..6 {
        d.event(key(KeyCode::Backspace));
    }
    assert!(d.state.shell_mode);
    d.event(key(KeyCode::Backspace));
    assert!(!d.state.shell_mode);
    assert_eq!(input_row(&d), "❯ Try \"fix typecheck errors\"");
}

#[test]
fn a_shell_line_runs_through_the_kernel_and_its_output_hangs_under_the_echo() {
    let mut d = driver("");
    typed(&mut d, "!echo hi");
    d.event(key(KeyCode::Enter));
    assert!(!d.state.shell_mode);
    assert_eq!(d.kernel.shell, vec!["echo hi".to_string()]);
    let cells = d.state.transcript.cells();
    assert_eq!(cells[cells.len() - 2].kind, CellKind::User);
    assert_eq!(cells[cells.len() - 2].text, "!echo hi");
    assert_eq!(last(&d), (CellKind::CommandResult, "ran echo hi".into()));
    assert!(d.rows().iter().any(|r| r == "  ⎿  ran echo hi"));
    assert!(!d.state.is_generating());
    assert!(d.kernel.inputs.is_empty());
    assert_eq!(d.state.history.last().unwrap(), "!echo hi");

    type_and_enter(&mut d, "!true");
    assert_eq!(last(&d), (CellKind::CommandResult, "(No output)".into()));
    type_and_enter(&mut d, "! false ");
    assert_eq!(last(&d), (CellKind::Error, "! error: ShellFailed".into()));

    d.event(key(KeyCode::Up));
    assert!(d.state.shell_mode);
    assert_eq!(d.state.composer.text(), " false");
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), "true");
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Down));
    assert!(!d.state.shell_mode);
    assert!(d.state.composer.is_empty());
}

#[test]
fn shell_output_text_reads_stdout_and_stderr_from_the_tool_result() {
    use metacodes_tui::app::shell_output_text;
    let inner = serde_json::json!({"stdout": "a\n", "stderr": "warn\n"}).to_string();
    let json = serde_json::json!({"result": inner}).to_string();
    assert_eq!(shell_output_text(&json), "a\nwarn");
    assert_eq!(shell_output_text("{}"), "(No output)");
}

#[test]
fn shift_tab_cycles_default_accept_edits_and_bypass_during_a_reply_too() {
    let mut d = driver("user q\nassistant a\nend\n");
    d.event(key(KeyCode::BackTab));
    assert_eq!(d.state.info.permission_mode, "accept_edits");
    assert_eq!(d.kernel.modes, vec!["accept_edits".to_string()]);
    assert_eq!(
        d.rows().last().unwrap().split("  ").next().unwrap(),
        " ⏵⏵ accept edits on (shift+tab to cycle)"
    );
    d.event(key(KeyCode::BackTab));
    assert_eq!(d.state.info.permission_mode, "full_access");
    assert_eq!(d.kernel.modes.last().unwrap(), "full_access");
    assert_eq!(
        d.rows().last().unwrap().split("  ").next().unwrap(),
        " ⏵⏵ full access on (shift+tab to cycle)"
    );
    d.event(key(KeyCode::BackTab));
    assert_eq!(d.state.info.permission_mode, "default");
    assert_eq!(
        d.rows().last().unwrap().split("  ").next().unwrap(),
        " ? for shortcuts"
    );
    d.advance(2);
    assert!(d.state.is_generating());
    d.event(key(KeyCode::BackTab));
    assert_eq!(d.state.info.permission_mode, "accept_edits");
    assert_eq!(d.kernel.modes.len(), 4);
    use metacodes_tui::app::next_permission_mode;
    assert_eq!(next_permission_mode("auto", true), "default");
    assert_eq!(next_permission_mode("full_access", true), "default");
    assert_eq!(next_permission_mode("prompt", true), "accept_edits");
    assert_eq!(next_permission_mode("accept_edits", true), "full_access");
    assert_eq!(next_permission_mode("accept_edits", false), "default");
}

#[test]
fn shift_tab_skips_bypass_when_settings_disable_it() {
    let mut d = driver("user q\nassistant a\nend\n");
    d.state.info.bypass_disabled = true;
    d.event(key(KeyCode::BackTab));
    assert_eq!(d.state.info.permission_mode, "accept_edits");
    d.event(key(KeyCode::BackTab));
    assert_eq!(d.state.info.permission_mode, "default");
    assert_eq!(
        d.kernel.modes,
        vec!["accept_edits".to_string(), "default".to_string()]
    );
}

#[test]
fn mode_command_refuses_bypass_and_auto_before_the_kernel_is_asked_when_settings_disable_them() {
    let mut d = driver("user q\nassistant a\nend\n");
    d.state.info.bypass_disabled = true;
    typed(&mut d, "/mode bypassPermissions");
    d.event(key(KeyCode::Enter));
    assert_eq!(d.state.info.permission_mode, "default");
    assert!(d.kernel.modes.is_empty());
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "Permission mode not changed: full access is disabled by settings (disableBypassPermissionsMode)".into()
        )
    );
    d.state.composer.set_text("");
    typed(&mut d, "/mode auto");
    d.event(key(KeyCode::Enter));
    assert!(d.kernel.modes.is_empty());
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "Permission mode not changed: auto is disabled by settings (disableBypassPermissionsMode)".into()
        )
    );
    d.state.composer.set_text("");
    d.state.info.bypass_disabled = false;
    d.state.info.auto_disabled = true;
    typed(&mut d, "/mode auto");
    d.event(key(KeyCode::Enter));
    assert!(d.kernel.modes.is_empty());
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "Permission mode not changed: auto is disabled by settings (disableAutoMode)".into()
        )
    );
}

#[test]
fn typing_mode_and_a_space_lists_the_five_modes_with_descriptions_shift_tab_three_first() {
    let mut d = driver("user q\nassistant a\nend\n");
    typed(&mut d, "/mode ");
    let menu = d.state.slash_menu();
    let names: Vec<&str> = menu.iter().map(|c| c.name).collect();
    assert_eq!(
        names,
        vec![
            "/mode default",
            "/mode accept edits",
            "/mode full access",
            "/mode auto",
            "/mode allow rules only",
        ]
    );
    assert!(menu.iter().all(|c| !c.desc.english().is_empty()));
}

#[test]
fn tab_after_mode_completes_the_name_and_enter_applies_the_highlighted_mode() {
    let mut d = driver("user q\nassistant a\nend\n");
    typed(&mut d, "/mode");
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.draft_text(), "/mode ");
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.draft_text(), "/mode full access");
    d.event(key(KeyCode::Enter));
    assert_eq!(d.kernel.modes, vec!["bypassPermissions".to_string()]);
    assert_eq!(d.state.info.permission_mode, "full_access");
}

#[test]
fn shift_tab_while_the_kernel_is_busy_waits_for_the_turn_to_end() {
    let mut d = driver("user q\nassistant a\nend\n");
    d.advance(2);
    assert!(d.state.is_generating());
    d.kernel.refuse_mode = Some("Busy: Session has an active facade call".into());
    d.event(key(KeyCode::BackTab));
    assert_eq!(d.state.info.permission_mode, "default");
    assert!(d.kernel.modes.is_empty());
    assert_eq!(
        d.rows().last().unwrap().split("  ").next().unwrap(),
        " default → accept edits once this turn ends · esc to interrupt"
    );
    d.event(key(KeyCode::BackTab));
    assert_eq!(d.state.pending_mode.as_deref(), Some("full_access"));
    d.event(key(KeyCode::BackTab));
    assert_eq!(d.state.pending_mode, None);
    assert_eq!(
        d.rows().last().unwrap().split("  ").next().unwrap(),
        " esc to interrupt"
    );
    d.event(key(KeyCode::BackTab));
    assert_eq!(d.state.pending_mode.as_deref(), Some("accept_edits"));
    d.kernel.refuse_mode = None;
    d.advance(1);
    assert!(!d.state.is_generating());
    assert_eq!(d.kernel.modes, vec!["accept_edits".to_string()]);
    assert_eq!(d.state.info.permission_mode, "accept_edits");
    assert_eq!(d.state.pending_mode, None);
    assert_eq!(
        d.rows().last().unwrap().split("  ").next().unwrap(),
        " ⏵⏵ accept edits on (shift+tab to cycle)"
    );
}

#[test]
fn shift_tab_pending_from_a_mode_shows_both_and_a_refusal_is_said() {
    let mut d = driver("user q\nassistant a\nend\n");
    d.event(key(KeyCode::BackTab));
    assert_eq!(d.state.info.permission_mode, "accept_edits");
    d.advance(2);
    d.kernel.refuse_mode = Some("Busy".into());
    d.event(key(KeyCode::BackTab));
    assert_eq!(
        d.rows().last().unwrap().split("  ").next().unwrap(),
        " ⏵⏵ accept edits → full access once this turn ends · esc to interrupt"
    );
    d.kernel.refuse_mode = Some("InvalidArgument: unknown permission mode".into());
    d.event(key(KeyCode::BackTab));
    assert_eq!(d.state.pending_mode, None);
    assert_eq!(
        last(&d),
        (
            CellKind::ResultWarn,
            "Permission mode not changed: InvalidArgument: unknown permission mode".into()
        )
    );
}

fn ctrl_key(c: char) -> Event {
    Event::Key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::CONTROL))
}

#[test]
fn ctrl_underscore_undoes_a_typing_run_as_one_step_and_each_other_edit_on_its_own() {
    let mut d = driver("");
    typed(&mut d, "ab");
    d.event(key(KeyCode::Backspace));
    assert_eq!(d.state.composer.text(), "a");
    d.event(ctrl_key('_'));
    assert_eq!(d.state.composer.text(), "ab");
    d.event(ctrl_key('_'));
    assert_eq!(d.state.composer.text(), "");
    assert_eq!(d.state.composer.cursor(), 0);
    d.event(ctrl_key('_'));
    assert_eq!(d.state.composer.text(), "");

    typed(&mut d, "hello world");
    d.event(ctrl_key('w'));
    d.event(ctrl_key('a'));
    d.event(ctrl_key('k'));
    assert_eq!(d.state.composer.text(), "");
    d.event(ctrl_key('7'));
    assert_eq!(d.state.composer.text(), "hello ");
    assert_eq!(d.state.composer.cursor(), 0);
    d.event(ctrl_key('/'));
    assert_eq!(d.state.composer.text(), "hello world");
    assert_eq!(d.state.composer.cursor(), 11);
}

#[test]
fn moving_the_cursor_starts_a_new_typing_step() {
    let mut d = driver("");
    typed(&mut d, "abc");
    d.event(key(KeyCode::Left));
    typed(&mut d, "X");
    assert_eq!(d.state.composer.text(), "abXc");
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('-'),
        KeyModifiers::CONTROL | KeyModifiers::SHIFT,
    )));
    assert_eq!(d.state.composer.text(), "abc");
    assert_eq!(d.state.composer.cursor(), 2);
    d.event(ctrl_key('_'));
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn backslash_newline_and_paste_are_undoable() {
    let mut d = driver("");
    typed(&mut d, "ab\\");
    d.event(key(KeyCode::Enter));
    assert_eq!(d.state.composer.text(), "ab\n");
    d.event(Event::Paste("xyz".into()));
    assert_eq!(d.state.composer.text(), "ab\nxyz");
    d.event(ctrl_key('_'));
    assert_eq!(d.state.composer.text(), "ab\n");
    d.event(ctrl_key('_'));
    assert_eq!(d.state.composer.text(), "ab\\");
}

#[test]
fn undo_keeps_the_last_fifty_steps() {
    let mut d = driver("");
    for _ in 0..60 {
        typed(&mut d, "x");
        d.event(key(KeyCode::Backspace));
    }
    assert_eq!(
        d.state.composer.undo_depth(),
        metacodes_tui::composer::UNDO_MAX_DEPTH
    );
    for _ in 0..130 {
        d.event(ctrl_key('_'));
    }
    assert_eq!(d.state.composer.undo_depth(), 0);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn replacing_or_sending_the_line_forgets_the_undo_steps() {
    let mut d = driver("");
    typed(&mut d, "one");
    d.event(key(KeyCode::Enter));
    assert_eq!(d.state.composer.undo_depth(), 0);
    d.event(Event::Kernel(metacodes_tui::kernel::KernelMsg::RunEnded(
        metacodes_tui::kernel::RunEnd::new(metacodes_tui::kernel::RunOutcome::Completed, None),
    )));
    typed(&mut d, "draft");
    assert_eq!(d.state.composer.undo_depth(), 1);
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), "one");
    d.event(ctrl_key('_'));
    assert_eq!(d.state.composer.text(), "one");
}

const REFUSALS: [&str; 4] = ["not available", "not supported", "METACODES_TUI", "zig-tui"];

fn answer(line: &str) -> String {
    let mut d = driver("");
    d.state.preview = u64::MAX;
    let _ = metacodes_tui::commands::dispatch(&mut d.state, line);
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| c.text.as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

fn words(text: &str) -> Vec<String> {
    text.split(|c: char| !(c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '!'))
        .filter(|w| w.len() >= 2 && w.starts_with(|c: char| c.is_ascii_lowercase()))
        .map(str::to_string)
        .collect()
}

const LANGUAGE_PROBE_ENV: &str = "METACODES_TEST_LANGUAGE_PROBE";

#[test]
fn every_command_the_menu_and_help_list_runs_and_none_answers_that_it_cannot() {
    use metacodes_tui::commands::REGISTRY;
    let language_only = std::env::var_os(LANGUAGE_PROBE_ENV).is_some();
    for cmd in metacodes_tui::composer::complete::TABLE {
        let name = cmd.name.strip_prefix('/').unwrap();
        if language_only && name != "language" {
            continue;
        }
        if !language_only && name == "language" {
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "every_command_the_menu_and_help_list_runs_and_none_answers_that_it_cannot",
                    "--nocapture",
                ])
                .env(LANGUAGE_PROBE_ENV, "1")
                .status()
                .unwrap();
            assert!(status.success(), "/language probe failed: {status}");
            continue;
        }
        let Some(registered) = REGISTRY.iter().find(|c| c.name == name) else {
            panic!("{} is listed but not registered", cmd.name);
        };
        let mut probes = std::collections::BTreeSet::from([String::new()]);
        probes.extend(words(cmd.desc.english()));
        probes.extend(words(cmd.hint));
        probes.extend(words(registered.description));
        for args in ["", "zz-unknown"] {
            probes.extend(words(&answer(&format!("{} {args}", cmd.name))));
        }
        for word in probes {
            for args in [word.clone(), format!("{word} x"), format!("{word} 1 2")] {
                let line = format!("{} {args}", cmd.name);
                let text = answer(line.trim_end());
                for refusal in REFUSALS {
                    assert!(!text.contains(refusal), "{line}: {text}");
                }
            }
        }
    }
}

#[test]
fn teamwork_is_listed_only_while_its_preview_feature_is_on() {
    use metacodes_tui::app::help::HelpDialog;
    use metacodes_tui::app::preview::TEAMWORK;
    use metacodes_tui::composer::complete::compute;
    for (preview, listed) in [(0, false), (TEAMWORK, true), (!TEAMWORK, false)] {
        let mut d = driver("");
        d.state.preview = preview;
        let help = HelpDialog::new(preview);
        assert_eq!(
            help.commands().any(|c| c.name == "/teamwork"),
            listed,
            "{preview}"
        );
        let report = metacodes_tui::app::lines::help_report(&d.state, 80);
        assert_eq!(report.contains("/teamwork"), listed, "{report}");
        d.event(Event::Paste("/team".into()));
        assert_eq!(
            d.state.slash_menu().iter().any(|c| c.name == "/teamwork"),
            listed
        );
        let found = compute("/team", 5, Path::new("/work/project"), preview);
        assert_eq!(found.candidates.contains(&"/teamwork".to_string()), listed);
        assert_eq!(
            closest_command("/teamwrk", preview).as_deref() == Some("/teamwork"),
            listed
        );
    }
}

#[test]
fn the_footer_hint_names_only_commands_this_interface_runs() {
    use metacodes_tui::commands::REGISTRY;
    for hint in metacodes_tui::view::SHORTCUTS {
        for word in hint.split_whitespace() {
            let Some(name) = word.strip_prefix('/') else {
                continue;
            };
            if name.is_empty() {
                continue;
            }
            assert!(REGISTRY.iter().any(|c| c.name == name), "{hint}");
        }
    }
}

#[test]
fn a_line_is_a_command_only_when_a_valid_name_follows_the_slash() {
    use metacodes_tui::commands::REGISTRY;
    use metacodes_tui::commands::is_command_line;
    for c in REGISTRY {
        assert!(is_command_line(&format!("/{}", c.name)), "{}", c.name);
    }
    for line in [
        "/clear",
        "/clera now",
        "/地址库",
        "/a:b",
        "/a-b x",
        "  /help  ",
    ] {
        assert!(is_command_line(line), "{line}");
    }
    for line in [
        "/",
        "/usr/bin/env",
        "/Users/me/Desktop/some-project 读取这个项目",
        "/-x",
        "/:x",
        "/a.b",
        "/a\u{200b}b",
        "hello /clear",
    ] {
        assert!(!is_command_line(line), "{line}");
    }
}

#[test]
fn an_absolute_path_at_the_start_of_a_prompt_goes_to_the_model() {
    let mut d = driver("");
    let prompt = "/Users/me/Desktop/some-project 读取这个项目，告诉我这个项目是干啥";
    type_and_enter(&mut d, prompt);
    assert_eq!(texts(&d, CellKind::User), vec![prompt.to_string()]);
    assert_eq!(d.kernel.inputs, vec![prompt.to_string()]);
    assert!(
        texts(&d, CellKind::WarnMark).is_empty(),
        "{:?}",
        texts(&d, CellKind::WarnMark)
    );
    d.kernel.inputs.clear();
    type_and_enter(&mut d, "/usr/bin/env");
    assert!(
        texts(&d, CellKind::WarnMark).is_empty(),
        "{:?}",
        texts(&d, CellKind::WarnMark)
    );
    assert_eq!(d.kernel.inputs, vec!["/usr/bin/env".to_string()]);
}

#[test]
fn a_line_is_a_command_only_where_zig_takes_it_as_one_and_is_sent_whole_otherwise() {
    for prompt in ["/model\u{3000}glm-5", "/clear\u{a0}", "/model\u{2003}"] {
        let mut d = driver("");
        assert!(
            !metacodes_tui::commands::is_command_line(prompt),
            "{prompt:?}"
        );
        type_and_enter(&mut d, prompt);
        assert!(d.state.picker.is_none(), "{prompt:?}");
        assert_eq!(d.kernel.inputs, vec![prompt.to_string()], "{prompt:?}");
        assert!(
            texts(&d, CellKind::WarnMark).is_empty(),
            "{prompt:?}: {:?}",
            texts(&d, CellKind::WarnMark)
        );
    }
    for command in [
        " \t/help \r\n",
        "/help\t",
        "/model\tglm",
        "/help\nwhat does this do",
    ] {
        let mut d = driver("");
        assert!(
            metacodes_tui::commands::is_command_line(command),
            "{command:?}"
        );
        type_and_enter(&mut d, command);
        assert!(
            d.kernel.inputs.is_empty(),
            "{command:?}: {:?}",
            d.kernel.inputs
        );
    }
}

fn console_records(d: &mut Driver, text: &str, gap: std::time::Duration) {
    for ch in text.chars() {
        let (code, modifiers) = match ch {
            '\r' => (KeyCode::Enter, KeyModifiers::NONE),
            '\x1b' => (KeyCode::Esc, KeyModifiers::NONE),
            '\n' => (KeyCode::Char('j'), KeyModifiers::CONTROL),
            c if c.is_ascii_uppercase() => (KeyCode::Char(c), KeyModifiers::SHIFT),
            c => (KeyCode::Char(c), KeyModifiers::NONE),
        };
        for kind in [KeyEventKind::Press, KeyEventKind::Release] {
            d.event(Event::Key(KeyEvent::new_with_kind(code, modifiers, kind)));
            d.state.clock += gap;
        }
    }
}

fn settle_burst(d: &mut Driver) {
    d.state.clock += std::time::Duration::from_millis(200);
    d.event(Event::Tick);
}

#[test]
fn a_windows_terminal_paste_of_cjk_lines_fills_the_composer_and_submits_nothing() {
    let mut d = driver("");
    console_records(
        &mut d,
        "第一行\r第二行\r",
        std::time::Duration::from_micros(100),
    );
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "第一行\n第二行\n");
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(d.kernel.inputs.is_empty());

    d.event(key(KeyCode::Enter));
    assert_eq!(
        texts(&d, CellKind::User),
        vec!["第一行\n第二行\n".to_string()]
    );
}

#[test]
fn a_conhost_paste_delivered_in_chunks_keeps_every_line_in_the_draft() {
    let mut d = driver("");
    for chunk in ["第一", "行\r第", "二行\rok\ra\rb"] {
        console_records(&mut d, chunk, std::time::Duration::from_micros(50));
        d.state.clock += std::time::Duration::from_millis(3);
    }
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "第一行\n第二行\nok\na\nb");
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(d.kernel.inputs.is_empty());
}

#[test]
fn single_character_lines_pasted_as_key_events_keep_their_order() {
    let mut d = driver("");
    console_records(&mut d, "a\rb\rc", std::time::Duration::from_micros(100));
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "a\nb\nc");
    assert!(texts(&d, CellKind::User).is_empty());
}

#[test]
fn an_enter_typed_after_a_pause_still_submits() {
    let mut d = driver("");
    console_records(&mut d, "你好", std::time::Duration::from_micros(100));
    settle_burst(&mut d);
    console_records(&mut d, "\r", std::time::Duration::from_micros(100));
    assert_eq!(texts(&d, CellKind::User), vec!["你好".to_string()]);

    typed(&mut d, "ls");
    console_records(&mut d, "\r", std::time::Duration::from_micros(100));
    assert_eq!(
        texts(&d, CellKind::User),
        vec!["你好".to_string(), "ls".to_string()]
    );
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn an_input_method_commit_then_enter_a_millisecond_later_submits() {
    let mut d = driver("");
    console_records(&mut d, "你", std::time::Duration::from_micros(100));
    d.state.clock += std::time::Duration::from_millis(1);
    console_records(&mut d, "\r", std::time::Duration::from_micros(100));
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(d.state.composer.burst_pending());
    settle_burst(&mut d);
    assert_eq!(texts(&d, CellKind::User), vec!["你".to_string()]);
    assert_eq!(d.kernel.inputs, vec!["你".to_string()]);
    assert_eq!(d.state.composer.text(), "");
    assert!(!d.state.composer.burst_pending());
}

#[test]
fn a_single_line_paste_ending_in_a_newline_submits_once_like_the_zig_repl() {
    let mut d = driver("");
    console_records(
        &mut d,
        "hello world\r",
        std::time::Duration::from_micros(100),
    );
    assert!(texts(&d, CellKind::User).is_empty());
    settle_burst(&mut d);
    assert_eq!(texts(&d, CellKind::User), vec!["hello world".to_string()]);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn a_held_enter_followed_by_typing_after_the_interval_submits_first() {
    let mut d = driver("");
    console_records(&mut d, "你好", std::time::Duration::from_micros(100));
    console_records(&mut d, "\r", std::time::Duration::from_micros(100));
    d.state.clock += std::time::Duration::from_millis(100);
    console_records(&mut d, "x", std::time::Duration::from_micros(100));
    assert_eq!(texts(&d, CellKind::User), vec!["你好".to_string()]);
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "x");
}

#[test]
fn an_explicit_paste_after_a_held_enter_keeps_the_burst_and_the_newline() {
    let mut d = driver("");
    console_records(&mut d, "hello\r", std::time::Duration::from_micros(100));
    d.event(Event::Paste("X".into()));
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "hello\nX");
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(d.kernel.inputs.is_empty());
}

#[test]
fn line_feeds_in_a_paste_without_markers_fill_the_draft_and_submit_nothing() {
    let mut d = driver("");
    console_records(
        &mut d,
        "one\ntwo\nthree\n",
        std::time::Duration::from_micros(100),
    );
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "one\ntwo\nthree\n");
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(d.kernel.inputs.is_empty());

    d.event(key(KeyCode::Enter));
    assert_eq!(d.kernel.inputs, vec!["one\ntwo\nthree\n".to_string()]);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn f1_during_a_reply_neither_interrupts_nor_types() {
    let mut d = driver("user q\nassistant a\nend\n");
    d.advance(2);
    assert!(d.state.is_generating());
    d.event(key(KeyCode::F(1)));
    assert!(d.state.is_generating(), "F1 does not interrupt the reply");
    assert!(d.state.draft_is_empty(), "{:?}", d.state.draft_text());
}

#[test]
fn a_single_line_paste_ending_in_a_line_feed_stays_in_the_draft() {
    let mut d = driver("");
    console_records(
        &mut d,
        "hello world\n",
        std::time::Duration::from_micros(100),
    );
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "hello world\n");
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(d.kernel.inputs.is_empty());
    assert!(!d.state.composer.burst_pending());
}

#[test]
fn a_line_feed_paste_that_arrives_slowly_is_not_submitted_partway() {
    let mut d = driver("");
    for chunk in ["one\n", "two\n", "three"] {
        console_records(&mut d, chunk, std::time::Duration::from_micros(100));
        d.state.clock += std::time::Duration::from_millis(100);
        d.event(Event::Tick);
    }
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "one\ntwo\nthree");
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(d.kernel.inputs.is_empty());
}

#[test]
fn single_character_lines_pasted_with_line_feeds_keep_their_order() {
    let mut d = driver("");
    console_records(&mut d, "a\nb\nc", std::time::Duration::from_micros(100));
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "a\nb\nc");
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(d.kernel.inputs.is_empty());
}

#[test]
fn a_typed_line_feed_between_two_letters_keeps_both_in_one_draft() {
    let mut d = driver("");
    for chunk in ["a", "\n", "b"] {
        console_records(&mut d, chunk, std::time::Duration::from_micros(100));
        settle_burst(&mut d);
    }
    assert_eq!(d.state.composer.text(), "a\nb");
    assert!(d.kernel.inputs.is_empty());

    d.event(key(KeyCode::Enter));
    assert_eq!(d.kernel.inputs, vec!["a\nb".to_string()]);
}

#[test]
fn esc_cr_in_a_bracketed_paste_is_one_line_break_in_the_draft_and_the_message() {
    let mut d = driver("");
    d.event(Event::Paste("first\x1b\rsecond".into()));
    assert_eq!(d.state.composer.text(), "first\nsecond");
    d.event(key(KeyCode::Enter));
    assert_eq!(d.kernel.inputs, vec!["first\nsecond".to_string()]);
}

#[test]
fn a_bracketed_paste_keeps_no_escape_character_or_sequence() {
    let mut d = driver("");
    d.event(Event::Paste(
        "\x1b[31mred\x1b[0m a\x1bb \x1b]0;title\x07c\x1b\r\nd\x1b".into(),
    ));
    assert_eq!(d.state.composer.text(), "red ab c\nd");
}

#[test]
fn an_unclosed_escape_sequence_in_a_paste_drops_only_the_escape() {
    use metacodes_tui::composer::paste::without_escapes;
    let cases = [
        ("hello \x1b[31\nworld", "hello [31\nworld"),
        ("hello \x1b[31中文的段落\n后面", "hello [31中文的段落\n后面"),
        (
            "hello \x1b]0;broken\nline2\nline3",
            "hello ]0;broken\nline2\nline3",
        ),
        ("tail \x1b[12", "tail [12"),
        ("tail \x1b]2;title", "tail ]2;title"),
        ("a \x1b]0;x\x1bb c", "a ]0;xb c"),
        ("\x1b[1;31mred\x1b[0m \x1b]0;t\x1b\\ok", "red ok"),
    ];
    for (pasted, kept) in cases {
        assert_eq!(without_escapes(pasted.to_string()), kept, "{pasted:?}");
    }
    let mut d = driver("");
    d.event(Event::Paste("hello \x1b[31\nworld".into()));
    assert_eq!(d.state.composer.text(), "hello [31\nworld");
}

#[test]
fn a_large_bracketed_paste_with_esc_cr_is_stored_without_the_escape() {
    let root = tempfile::tempdir().unwrap();
    let mut d = driver("");
    d.state.state_root = Some(root.path().to_path_buf());
    d.event(Event::Paste("one\x1b\rtwo\x1b\rthree\x1b\rfour".into()));
    assert_eq!(d.state.composer.text(), "[Pasted text #1 +3 lines]");
    let stored = root.path().join("pastes").join("1.txt");
    assert_eq!(
        std::fs::read_to_string(stored).unwrap(),
        "one\ntwo\nthree\nfour"
    );
    d.event(key(KeyCode::Enter));
    assert_eq!(d.kernel.inputs, vec!["one\ntwo\nthree\nfour".to_string()]);
}

#[test]
fn esc_cr_in_a_paste_of_key_events_is_one_line_break_and_sends_nothing() {
    let mut d = driver("");
    console_records(
        &mut d,
        "first\x1b\rsecond",
        std::time::Duration::from_micros(100),
    );
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "first\nsecond");
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(d.kernel.inputs.is_empty());
    d.event(key(KeyCode::Enter));
    assert_eq!(d.kernel.inputs, vec!["first\nsecond".to_string()]);
}

#[test]
fn an_escape_character_inside_a_burst_of_key_events_never_reaches_the_draft() {
    let mut d = driver("");
    for ch in "first\x1b[31mred\x1b[0m \x1b\rsecond".chars() {
        let code = match ch {
            '\r' => KeyCode::Enter,
            c => KeyCode::Char(c),
        };
        d.event(key(code));
        d.state.clock += std::time::Duration::from_micros(100);
    }
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "firstred \nsecond");
    assert!(d.kernel.inputs.is_empty());
    d.event(key(KeyCode::Enter));
    assert_eq!(d.kernel.inputs, vec!["firstred \nsecond".to_string()]);
}

#[test]
fn a_windows_console_paste_whose_escapes_arrive_as_esc_keys_keeps_no_colour_code() {
    let mut d = driver("");
    console_records(
        &mut d,
        "first \x1b[31mred\x1b[0m\r\x1b[1;32mgreen\x1b[0m line",
        std::time::Duration::from_micros(100),
    );
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "first red\ngreen line");
    assert!(d.kernel.inputs.is_empty());
    d.event(key(KeyCode::Enter));
    assert_eq!(d.kernel.inputs, vec!["first red\ngreen line".to_string()]);
}

#[test]
fn a_short_windows_console_paste_of_cjk_text_with_esc_keys_keeps_no_colour_code() {
    let mut d = driver("");
    console_records(
        &mut d,
        "错误：\x1b[31m失败\x1b[0m",
        std::time::Duration::from_micros(100),
    );
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "错误：失败");
    assert!(d.kernel.inputs.is_empty());
}

#[test]
fn a_windows_console_paste_that_starts_with_an_esc_key_keeps_no_colour_code() {
    let mut d = driver("");
    console_records(
        &mut d,
        "\x1b[31mred\x1b[0m alert",
        std::time::Duration::from_micros(100),
    );
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "red alert");
    assert!(d.kernel.inputs.is_empty());
}

#[test]
fn an_esc_typed_after_a_pause_still_arms_clearing_the_draft() {
    let mut d = driver("");
    typed(&mut d, "draft");
    settle_burst(&mut d);
    d.event(key(KeyCode::Esc));
    assert_eq!(d.notice().as_deref(), Some("Esc again to clear"));
    d.event(key(KeyCode::Esc));
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn a_large_paste_of_key_events_folds_into_one_placeholder_with_its_last_line_feed() {
    let root = tempfile::tempdir().unwrap();
    let mut d = driver("");
    d.state.state_root = Some(root.path().to_path_buf());
    let lines: Vec<String> = (0..80)
        .map(|i| format!("pasted line {i:02} {}", "x".repeat(48)))
        .collect();
    console_records(
        &mut d,
        &format!("{}\r", lines.join("\r")),
        std::time::Duration::from_micros(100),
    );
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "[Pasted text #1 +80 lines]");
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(d.kernel.inputs.is_empty());
    let pasted = format!("{}\n", lines.join("\n"));
    let stored = root.path().join("pastes").join("1.txt");
    assert_eq!(std::fs::read_to_string(stored).unwrap(), pasted);

    d.event(key(KeyCode::Enter));
    assert_eq!(d.kernel.inputs, vec![pasted]);
}

#[test]
fn a_long_single_line_paste_of_key_events_ending_in_enter_folds_and_submits_nothing() {
    let root = tempfile::tempdir().unwrap();
    let mut d = driver("");
    d.state.state_root = Some(root.path().to_path_buf());
    let line = "y".repeat(2000);
    console_records(
        &mut d,
        &format!("{line}\r"),
        std::time::Duration::from_micros(10),
    );
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "[Pasted text #1 +1 lines]");
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(d.kernel.inputs.is_empty());
}

#[test]
fn a_key_event_paste_that_pauses_inside_its_last_line_does_not_submit_on_its_last_enter() {
    let mut d = driver("");
    console_records(
        &mut d,
        "lf alpha\rlf beta\rlf gam",
        std::time::Duration::from_micros(100),
    );
    d.state.clock += std::time::Duration::from_millis(70);
    d.event(Event::Tick);
    console_records(&mut d, "ma\r", std::time::Duration::from_micros(100));
    settle_burst(&mut d);
    assert!(texts(&d, CellKind::User).is_empty());
    assert!(d.kernel.inputs.is_empty());
    assert_eq!(d.state.composer.text(), "lf alpha\nlf beta\nlf gamma\n");
}

#[test]
fn an_enter_right_after_a_key_event_paste_has_landed_sends_it() {
    let mut d = driver("");
    console_records(
        &mut d,
        "burst alpha\rburst beta\rburst gamma",
        std::time::Duration::from_micros(100),
    );
    d.state.clock += std::time::Duration::from_millis(70);
    d.event(Event::Tick);
    assert_eq!(
        d.state.composer.text(),
        "burst alpha\nburst beta\nburst gamma"
    );
    d.state.clock += std::time::Duration::from_millis(10);
    console_records(&mut d, "\r", std::time::Duration::from_micros(100));
    assert_eq!(
        d.kernel.inputs,
        vec!["burst alpha\nburst beta\nburst gamma".to_string()]
    );
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn typing_is_never_folded_and_its_enter_submits() {
    let root = tempfile::tempdir().unwrap();
    let mut d = driver("");
    d.state.state_root = Some(root.path().to_path_buf());
    console_records(
        &mut d,
        "one\ntwo\nthree\nfour\nfive",
        std::time::Duration::from_millis(40),
    );
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "one\ntwo\nthree\nfour\nfive");
    console_records(&mut d, "\r", std::time::Duration::from_micros(100));
    assert_eq!(
        d.kernel.inputs,
        vec!["one\ntwo\nthree\nfour\nfive".to_string()]
    );
    assert!(!root.path().join("pastes").exists());

    console_records(&mut d, "abc", std::time::Duration::from_millis(20));
    settle_burst(&mut d);
    console_records(&mut d, "\r", std::time::Duration::from_micros(100));
    assert_eq!(
        d.kernel.inputs,
        vec!["one\ntwo\nthree\nfour\nfive".to_string(), "abc".to_string()]
    );
}

#[test]
fn a_tab_in_a_paste_without_markers_is_sent_as_a_tab() {
    let mut d = driver("");
    unbracketed_burst(&mut d, "col1\tcol2");
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "col1\tcol2");
    d.event(key(KeyCode::Enter));
    assert_eq!(d.kernel.inputs, vec!["col1\tcol2".to_string()]);
}

#[test]
fn a_tab_typed_after_a_pause_still_completes() {
    let mut d = driver("");
    unbracketed_burst(&mut d, "/hel");
    settle_burst(&mut d);
    d.event(key(KeyCode::Tab));
    assert_eq!(d.state.composer.text(), "/help");
}

#[test]
fn a_question_mark_inside_a_burst_is_text_not_the_help_toggle() {
    let mut d = driver("");
    console_records(&mut d, "a?", std::time::Duration::from_micros(100));
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "a?");
    assert!(!d.state.help_open);
}

#[test]
fn ctrl_c_during_a_burst_clears_the_buffered_text_too() {
    let mut d = driver("");
    console_records(&mut d, "hello", std::time::Duration::from_micros(100));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('c'),
        KeyModifiers::CONTROL,
    )));
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "");
    assert!(texts(&d, CellKind::User).is_empty());
}

#[test]
fn a_collapsed_paste_keeps_the_mode_indicator_in_the_footer() {
    let root = tempfile::tempdir().unwrap();
    let mut d = driver("");
    d.state.state_root = Some(root.path().to_path_buf());
    d.event(key(KeyCode::BackTab));
    d.event(Event::Paste("one\ntwo\nthree\nfour".into()));
    assert_eq!(d.state.composer.text(), "[Pasted text #1 +3 lines]");
    let footer = d.rows().last().unwrap().clone();
    assert!(
        footer.starts_with(" ⏵⏵ accept edits on"),
        "footer: {footer:?}"
    );
    assert!(!footer.contains("paste again"), "footer: {footer:?}");
}

#[test]
fn the_help_panel_closes_when_ctrl_r_opens_the_history_search() {
    let mut d = driver("");
    d.state.history = vec!["git status".into()];
    d.event(key(KeyCode::Char('?')));
    assert!(d.state.help_open);
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    assert!(!d.state.help_open);
    assert!(d.state.search.is_some());
    assert_eq!(d.rows().last().unwrap(), "(reverse-search)`':");
}

#[test]
fn ctrl_r_again_steps_to_older_history_matches_and_stops_at_the_oldest() {
    let mut d = driver("");
    d.state.history = vec![
        "git status".into(),
        "cargo test".into(),
        "git log".into(),
        "git add .".into(),
    ];
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    typed(&mut d, "git");
    assert_eq!(d.rows().last().unwrap(), "(reverse-search)`git': git add .");
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(d.rows().last().unwrap(), "(reverse-search)`git': git log");
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(
        d.rows().last().unwrap(),
        "(reverse-search)`git': git status"
    );
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    assert_eq!(
        d.rows().last().unwrap(),
        "(reverse-search)`git': git status"
    );
    typed(&mut d, "x");
    assert_eq!(d.rows().last().unwrap(), "(reverse-search)`gitx':");
    d.event(key(KeyCode::Enter));
    assert!(d.state.search.is_none());
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn a_question_mark_in_shell_mode_is_typed_not_the_shortcut_panel() {
    let mut d = driver("");
    typed(&mut d, "!");
    assert!(d.state.shell_mode);
    typed(&mut d, "?");
    assert!(!d.state.help_open);
    assert_eq!(d.state.composer.text(), "?");
    assert!(d.state.shell_mode);
}

#[test]
fn page_keys_while_a_slash_menu_is_open_do_not_scroll_the_conversation() {
    let mut control = driver("");
    for i in 0..60 {
        control
            .state
            .transcript
            .push(CellKind::ResultDim, &format!("line {i}"));
    }
    control.state.transcript.scroll_to_bottom();
    control.event(key(KeyCode::PageUp));
    assert!(
        !control.state.transcript.is_following(),
        "control: PageUp scrolls"
    );

    let mut d = driver("");
    for i in 0..60 {
        d.state
            .transcript
            .push(CellKind::ResultDim, &format!("line {i}"));
    }
    d.state.transcript.scroll_to_bottom();
    typed(&mut d, "/");
    assert!(!d.state.slash_menu().is_empty());
    let before = d.state.transcript.top_index(80, 10);
    d.event(key(KeyCode::PageUp));
    assert!(
        d.state.transcript.is_following(),
        "PageUp scrolled the conversation"
    );
    d.event(key(KeyCode::PageDown));
    assert!(d.state.transcript.is_following());
    assert_eq!(d.state.transcript.top_index(80, 10), before);
    assert_eq!(d.state.composer.text(), "/");
    assert!(!d.state.slash_menu().is_empty());
}

#[test]
fn ascii_then_cjk_typed_in_one_fast_stream_keeps_the_typed_order() {
    for text in [
        "/你好",
        "a你好",
        "a你b好c世",
        "你a好b",
        "ab你好",
        "/你帮我查看一下这个电脑上有什么skill",
    ] {
        let mut d = driver("");
        console_records(&mut d, text, std::time::Duration::from_micros(100));
        settle_burst(&mut d);
        assert_eq!(d.state.composer.text(), text, "{text}");
        assert!(texts(&d, CellKind::User).is_empty(), "{text}");
    }
}

#[test]
fn an_input_method_commit_after_typed_text_lands_after_it() {
    let mut d = driver("");
    console_records(&mut d, "x", std::time::Duration::from_micros(100));
    settle_burst(&mut d);
    console_records(&mut d, "你好世界", std::time::Duration::from_micros(100));
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "x你好世界");

    let mut d = driver("");
    console_records(&mut d, "a", std::time::Duration::from_micros(100));
    d.event(Event::Paste("你好".into()));
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "a你好");
}

#[test]
fn a_fast_ascii_and_cjk_line_ending_in_enter_submits_it_in_order() {
    let mut d = driver("");
    console_records(&mut d, "a你好\r", std::time::Duration::from_micros(100));
    settle_burst(&mut d);
    assert_eq!(texts(&d, CellKind::User), vec!["a你好".to_string()]);
    assert_eq!(d.kernel.inputs, vec!["a你好".to_string()]);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn a_fast_all_chinese_multiline_paste_longer_than_the_idle_timeout_submits_nothing() {
    let source: Vec<char> = "中文多行粘贴测试内容".chars().cycle().take(120).collect();
    for len in 1..=source.len() {
        let line: String = source[..len].iter().collect();
        let pasted = format!("{line}\r{line}\r{line}");
        let mut d = driver("");
        console_records(&mut d, &pasted, std::time::Duration::from_micros(500));
        settle_burst(&mut d);
        assert_eq!(
            d.state.composer.text(),
            format!("{line}\n{line}\n{line}"),
            "{len}"
        );
        assert!(texts(&d, CellKind::User).is_empty(), "{len}");
        assert!(d.kernel.inputs.is_empty(), "{len}");
    }
}

#[test]
fn a_fast_ascii_and_cjk_stream_typed_mid_draft_lands_at_the_cursor_in_order() {
    let mut d = driver("");
    console_records(&mut d, "前后", std::time::Duration::from_millis(50));
    settle_burst(&mut d);
    d.event(key(KeyCode::Left));
    console_records(&mut d, "a你好", std::time::Duration::from_micros(100));
    settle_burst(&mut d);
    assert_eq!(d.state.composer.text(), "前a你好后");
    assert!(texts(&d, CellKind::User).is_empty());
}

const CHINESE_LINE: &str = "/你帮我查看一下这个电脑上有什么skill";

#[test]
fn an_unregistered_chinese_slash_line_goes_to_the_model_verbatim_with_a_local_hint() {
    let mut d = driver("");
    type_and_enter(&mut d, CHINESE_LINE);
    assert_eq!(d.kernel.inputs, vec![CHINESE_LINE.to_string()]);
    let tail: Vec<(CellKind, String)> = d
        .state
        .transcript
        .cells()
        .iter()
        .rev()
        .take(2)
        .rev()
        .map(|c| (c.kind, c.text.clone()))
        .collect();
    assert_eq!(
        tail,
        vec![
            (CellKind::User, CHINESE_LINE.to_string()),
            (
                CellKind::WarnMark,
                format!(
                    "{CHINESE_LINE} is not a registered command or skill, so it was sent as a message."
                )
            ),
        ]
    );
    assert_eq!(d.state.history.last().unwrap(), CHINESE_LINE);
}

#[test]
fn an_unregistered_english_slash_line_goes_to_the_model_and_the_hint_names_the_closest_command() {
    let mut d = driver("");
    type_and_enter(&mut d, "/modle hello");
    assert_eq!(d.kernel.inputs, vec!["/modle hello".to_string()]);
    assert_eq!(texts(&d, CellKind::User), vec!["/modle hello".to_string()]);
    assert_eq!(
        texts(&d, CellKind::WarnMark),
        vec!["/modle is not a registered command or skill, so it was sent as a message. Did you mean /model?".to_string()]
    );
    assert!(
        texts(&d, CellKind::WarnMark)
            .iter()
            .all(|t| !d.kernel.inputs.concat().contains(t))
    );
}

#[test]
fn a_registered_command_still_runs_and_reaches_no_model() {
    let mut d = driver("");
    type_and_enter(&mut d, "/model");
    assert!(d.state.picker.is_some());
    assert!(d.kernel.inputs.is_empty());
    assert!(texts(&d, CellKind::WarnMark).is_empty());
}

#[test]
fn a_lone_slash_is_still_sent_as_a_message_without_a_hint() {
    let mut d = driver("");
    let fx = metacodes_tui::app::submit(&mut d.state, "/".into());
    d.apply_effects(fx);
    assert_eq!(d.kernel.inputs, vec!["/".to_string()]);
    assert_eq!(texts(&d, CellKind::User), vec!["/".to_string()]);
    assert!(texts(&d, CellKind::WarnMark).is_empty());
}

#[test]
fn an_unregistered_slash_line_without_a_model_is_refused_and_not_sent() {
    let mut d = driver("");
    d.state.info.unbound = Some("No model is set up.".into());
    type_and_enter(&mut d, "/modle hello");
    assert!(d.kernel.inputs.is_empty());
    assert_eq!(
        last(&d),
        (CellKind::ResultDanger, "No model is set up.".into())
    );
    assert_eq!(texts(&d, CellKind::User), vec!["/modle hello".to_string()]);
    assert!(texts(&d, CellKind::WarnMark).is_empty());
}

#[test]
fn an_unregistered_slash_line_typed_during_a_reply_is_steered_like_text_and_hinted_when_adopted() {
    let mut d = driver("user q\nassistant a\nadopt\nassistant b\nend\n");
    d.advance(2);
    type_and_enter(&mut d, "/modle hello");
    assert_eq!(d.state.queued.len(), 1);
    assert!(!d.state.queued[0].sent);
    assert!(d.kernel.submitted.is_empty());
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::CONTROL,
    )));
    assert!(d.state.queued[0].sent);
    assert_eq!(d.kernel.submitted, vec![(1, "/modle hello".to_string())]);
    assert!(texts(&d, CellKind::WarnMark).is_empty());

    d.advance(1);
    assert!(d.state.queued.is_empty());
    let tail: Vec<(CellKind, String)> = d
        .state
        .transcript
        .cells()
        .iter()
        .rev()
        .take(2)
        .rev()
        .map(|c| (c.kind, c.text.clone()))
        .collect();
    assert_eq!(
        tail,
        vec![
            (CellKind::User, "/modle hello".to_string()),
            (
                CellKind::WarnMark,
                "/modle is not a registered command or skill, so it was sent as a message. Did you mean /model?".to_string()
            ),
        ]
    );
    assert_eq!(d.state.history.last().unwrap(), "/modle hello");
    d.advance(2);
    assert!(!d.state.is_generating());
    assert_eq!(d.kernel.inputs, vec!["q".to_string()]);
}

#[test]
fn a_multi_line_slash_line_is_hinted_or_dispatched_by_the_name_on_its_first_line() {
    let mut d = driver("");
    type_and_enter(&mut d, "/modle\nhello");
    assert!(d.state.picker.is_none());
    type_and_enter(&mut d, "/model\nhello");
    assert_eq!(d.kernel.inputs, vec!["/modle\nhello".to_string()]);
    assert_eq!(
        texts(&d, CellKind::WarnMark),
        vec!["/modle is not a registered command or skill, so it was sent as a message. Did you mean /model?".to_string()]
    );
    assert!(d.state.picker.is_some());
}

fn unbracketed_burst(d: &mut Driver, text: &str) {
    for ch in text.chars() {
        let code = match ch {
            '\r' => KeyCode::Enter,
            '\t' => KeyCode::Tab,
            c => KeyCode::Char(c),
        };
        d.event(key(code));
        d.state.clock += std::time::Duration::from_micros(100);
    }
}

#[test]
fn space_dismisses_plain_slash_menu_and_unbracketed_slash_paste_runs_no_command() {
    let dir = project();
    let mut d = Driver::new("", 80, 24, dir.path());
    typed(&mut d, "/he");
    let rows = menu_rows(&d);
    assert!(
        rows.iter().any(|r| r.trim_start().starts_with("/help")),
        "{rows:#?}"
    );
    typed(&mut d, " ");
    assert!(menu_rows(&d).is_empty(), "{:#?}", d.rows());
    assert_eq!(d.state.composer.text(), "/he ");
    typed(&mut d, "x");
    assert!(menu_rows(&d).is_empty(), "{:#?}", d.rows());
    d.state.composer.set_text("");
    typed(&mut d, "/mode ");
    assert_eq!(
        menu_rows(&d).iter().filter(|r| !r.is_empty()).count(),
        5,
        "{:#?}",
        d.rows()
    );
    d.state.composer.set_text("");

    let senders: [fn(&mut Driver, &str); 2] = [unbracketed_burst, |d, text| {
        console_records(d, text, std::time::Duration::from_micros(100))
    }];
    for send in senders {
        let mut d = Driver::new("", 80, 24, dir.path());
        send(&mut d, "/help\rfoo");
        settle_burst(&mut d);
        assert_eq!(d.state.composer.text(), "/help\nfoo");
        assert!(texts(&d, CellKind::User).is_empty());
        assert!(d.kernel.inputs.is_empty());
        let rows = d.rows();
        assert!(
            !rows.iter().any(|r| r.contains("List available subagents")),
            "{rows:#?}"
        );

        let mut d = Driver::new("", 80, 24, dir.path());
        send(&mut d, "/he\r");
        settle_burst(&mut d);
        assert_eq!(texts(&d, CellKind::User), vec!["/he".to_string()]);
        assert_eq!(d.kernel.inputs, vec!["/he".to_string()]);
        assert_eq!(
            texts(&d, CellKind::WarnMark),
            vec![
                "/he is not a registered command or skill, so it was sent as a message."
                    .to_string()
            ]
        );
        assert!(d.state.composer.is_empty());
    }
}
