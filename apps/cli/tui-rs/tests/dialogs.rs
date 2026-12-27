mod common;

use std::path::Path;
use std::time::Duration;
use std::time::Instant;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::dialog::Dialog;
use metacodes_tui::app::gate::Admit;
use metacodes_tui::app::gate::Gate;
use metacodes_tui::app::gate::Timing;
use metacodes_tui::app::run::title_phase;
use metacodes_tui::app::settings;
use metacodes_tui::app::settings::PermissionPlaces;
use metacodes_tui::kernel::UiRequest;
use metacodes_tui::kernel::UiResponse;
use metacodes_tui::kernel::event::PermissionChoice;
use metacodes_tui::term::title;
use metacodes_tui::view;

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn ms(n: u64) -> Duration {
    Duration::from_millis(n)
}

fn text(lines: &[ratatui::text::Line<'_>]) -> Vec<String> {
    lines
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect()
}

fn dialog_text(d: &Driver) -> Vec<String> {
    text(&view::dialog::lines(&d.state, d.state.width))
}

fn advance_clock(d: &mut Driver, by: Duration) {
    d.state.clock += by;
}

#[test]
fn gate_refuses_keys_while_the_box_opens_or_typing_goes_on() {
    let t0 = Instant::now();
    let mut gate = Gate::new(Timing {
        paste_gap: None,
        ..Timing::INTERACTIVE
    });
    gate.shown(t0 + ms(1000));
    assert!(!gate.admits(t0 + ms(1000)));
    assert!(!gate.admits(t0 + ms(1350)));
    assert!(!gate.admits(t0 + ms(1700)));
    assert!(gate.admits(t0 + ms(2100)));
    assert!(gate.admits(t0 + ms(2150)));
}

#[test]
fn gate_closing_asks_for_another_quiet_spell() {
    let t0 = Instant::now();
    let mut gate = Gate::new(Timing::INTERACTIVE);
    gate.shown(t0);
    assert!(gate.admits(t0 + ms(500)));
    gate.close(t0 + ms(600));
    assert!(!gate.admits(t0 + ms(900)));
    assert!(!gate.admits(t0 + ms(1250)));
    assert!(gate.admits(t0 + ms(1650)));
}

#[test]
fn gate_never_admits_a_key_before_the_box_is_shown() {
    let t0 = Instant::now();
    let mut gate = Gate::new(Timing::INTERACTIVE);
    assert!(!gate.admits(t0 + ms(5000)));
    gate.shown(t0 + ms(6000));
    assert!(!gate.admits(t0 + ms(6010)));
    gate.shown(t0 + ms(6011));
    assert!(gate.admits(t0 + ms(6500)));
}

#[test]
fn gate_redraw_while_closed_restarts_the_spell_and_while_open_leaves_it_open() {
    let t0 = Instant::now();
    let mut gate = Gate::new(Timing::INTERACTIVE);
    gate.shown(t0);
    assert!(!gate.admits(t0 + ms(300)));
    gate.shown(t0 + ms(800));
    assert!(!gate.admits(t0 + ms(1000)));
    gate.shown(t0 + ms(1000));
    assert!(gate.admits(t0 + ms(1500)));
    gate.shown(t0 + ms(5000));
    assert!(gate.admits(t0 + ms(5000)));
}

#[test]
fn gate_immediate_timing_admits_every_key() {
    let t0 = Instant::now();
    let mut gate = Gate::new(Timing::IMMEDIATE);
    assert!(gate.admits(t0));
    gate.close(t0);
    assert!(gate.admits(t0));
    let k = KeyEvent::new(KeyCode::Char('y'), KeyModifiers::NONE);
    assert_eq!(gate.key(k, t0), Admit::Key(k));
}

#[test]
fn gate_holds_a_key_until_the_paste_gap_passes_and_a_burst_is_no_answer() {
    let t0 = Instant::now();
    let mut gate = Gate::new(Timing::INTERACTIVE);
    gate.shown(t0);
    let y = KeyEvent::new(KeyCode::Char('y'), KeyModifiers::NONE);
    assert_eq!(gate.key(y, t0 + ms(500)), Admit::Held);
    assert_eq!(gate.release(t0 + ms(505)), None);
    assert_eq!(gate.release(t0 + ms(510)), None);
    assert_eq!(gate.release(t0 + ms(511)), Some(y));
    assert_eq!(gate.key(y, t0 + ms(600)), Admit::Held);
    assert_eq!(gate.key(y, t0 + ms(603)), Admit::Burst);
    assert!(!gate.is_open());
    assert_eq!(gate.release(t0 + ms(700)), None);
}

fn permission_driver(cwd: &Path, script: &str) -> Driver {
    Driver::new(script, 80, 24, cwd)
}

#[test]
fn permission_box_refuses_a_key_typed_as_it_opens_and_takes_one_after_quiet() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = permission_driver(
        dir.path(),
        "user q\npermission Bash {\"command\":\"ls\"}\nend\n",
    );
    d.state.answer_timing = Timing::INTERACTIVE;
    d.advance(2);
    assert!(matches!(d.state.dialog, Some(Dialog::Permission(_))));
    d.event(key(KeyCode::Char('y')));
    assert!(d.state.dialog.is_some());
    assert!(d.kernel.answers.is_empty());
    advance_clock(&mut d, ms(200));
    d.event(key(KeyCode::Char('y')));
    assert!(d.state.dialog.is_some());
    advance_clock(&mut d, ms(450));
    d.event(key(KeyCode::Char('y')));
    assert!(d.state.dialog.is_some(), "held for the paste gap");
    advance_clock(&mut d, ms(20));
    d.event(Event::Tick);
    assert!(d.state.dialog.is_none());
    assert!(matches!(
        d.kernel.answers.last(),
        Some(UiResponse::Permission {
            choice: PermissionChoice::AllowOnce,
            ..
        })
    ));
}

#[test]
fn permission_box_takes_no_answer_from_a_paste_or_a_burst() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = permission_driver(
        dir.path(),
        "user q\npermission Bash {\"command\":\"ls\"}\nend\n",
    );
    d.state.answer_timing = Timing::INTERACTIVE;
    d.advance(2);
    advance_clock(&mut d, ms(500));
    d.event(Event::Paste("yes".into()));
    advance_clock(&mut d, ms(500));
    d.event(key(KeyCode::Char('y')));
    advance_clock(&mut d, ms(2));
    d.event(key(KeyCode::Char('e')));
    advance_clock(&mut d, ms(50));
    d.event(Event::Tick);
    assert!(d.state.dialog.is_some());
    assert!(d.kernel.answers.is_empty());
    advance_clock(&mut d, ms(500));
    d.event(key(KeyCode::Esc));
    assert!(d.state.dialog.is_none());
}

#[test]
fn esc_bypasses_the_gate() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = permission_driver(dir.path(), "user q\npermission Bash {}\nend\n");
    d.state.answer_timing = Timing::INTERACTIVE;
    d.advance(2);
    d.event(key(KeyCode::Esc));
    assert!(d.state.dialog.is_none());
    assert!(matches!(
        d.kernel.answers.last(),
        Some(UiResponse::Permission {
            choice: PermissionChoice::DenyOnce,
            ..
        })
    ));
}

fn project(dir: &Path) -> (std::path::PathBuf, std::path::PathBuf) {
    let root = dir.join("repo");
    let home = dir.join("home");
    std::fs::create_dir_all(root.join(".git")).unwrap();
    std::fs::create_dir_all(&home).unwrap();
    (root, home)
}

fn with_places(d: &mut Driver, root: &Path, home: &Path) {
    d.state.permission_places = PermissionPlaces::discover(root, Some(home.to_path_buf()));
}

#[test]
fn always_allow_is_offered_only_where_the_rule_comes_back() {
    let dir = tempfile::tempdir().unwrap();
    let (root, home) = project(dir.path());
    assert!(PermissionPlaces::discover(&root, Some(home.clone())).always_comes_back());
    assert!(PermissionPlaces::discover(&root.join("sub"), Some(home.clone())).always_comes_back());
    assert!(!PermissionPlaces::discover(&home, Some(home.clone())).always_comes_back());
    assert!(!PermissionPlaces::discover(&root, None).always_comes_back());
    assert!(!PermissionPlaces::discover(&root, Some("".into())).always_comes_back());

    let mut d = permission_driver(&root, "user q\npermission Bash {}\nend\n");
    d.advance(2);
    assert!(!dialog_text(&d).iter().any(|l| l.contains("[a]")));

    let mut d = permission_driver(&root, "user q\npermission Bash {}\nend\n");
    with_places(&mut d, &root, &home);
    d.advance(2);
    let lines = dialog_text(&d);
    let order: Vec<&str> = [
        "[y] Yes, once",
        "[a] Yes, and allow Bash in this",
        "[n] No",
        "[d] No, and deny Bash",
    ]
    .into_iter()
    .collect();
    let mut at = 0;
    for want in order {
        let pos = lines[at..]
            .iter()
            .position(|l| l.contains(want))
            .unwrap_or_else(|| panic!("{want} missing in {lines:#?}"));
        at += pos + 1;
    }
    assert!(lines.iter().any(|l| l.contains("project from now on")));

    let mut d = permission_driver(
        &root,
        "user q\npermission-hard Bash {\"command\":\"rm -rf x\"}\nend\n",
    );
    with_places(&mut d, &root, &home);
    d.advance(2);
    assert!(!dialog_text(&d).iter().any(|l| l.contains("[a]")));
    d.event(key(KeyCode::Char('a')));
    assert!(d.state.dialog.is_some());
}

#[test]
fn always_allow_writes_the_project_settings_and_imports_the_rules_after_the_run() {
    let dir = tempfile::tempdir().unwrap();
    let (root, home) = project(dir.path());
    std::fs::create_dir_all(root.join(".claude")).unwrap();
    std::fs::write(
        root.join(".claude/settings.json"),
        r#"{"permissions":{"deny":["Bash(git push)"]}}"#,
    )
    .unwrap();
    let mut d = permission_driver(
        &root,
        "user q\npermission Bash {}\npermission Write {}\nend\n",
    );
    with_places(&mut d, &root, &home);
    d.advance(2);
    d.event(key(KeyCode::Char('a')));
    assert!(matches!(
        d.kernel.answers.last(),
        Some(UiResponse::Permission {
            choice: PermissionChoice::AllowSession,
            ..
        })
    ));
    let written = std::fs::read_to_string(root.join(".claude/settings.local.json")).unwrap();
    assert_eq!(written, "{\"permissions\":{\"allow\":[\"Bash\"]}}\n");
    let persisted =
        d.state.transcript.cells().iter().any(|c| {
            c.text.starts_with("(persisted to ") && c.text.ends_with("settings.local.json)")
        });
    assert!(persisted);
    assert!(d.kernel.rule_updates.is_empty());
    d.advance(1);
    d.event(key(KeyCode::Char('d')));
    d.advance(1);
    assert!(!d.state.is_generating());
    let rules = d
        .kernel
        .rule_updates
        .last()
        .expect("rules imported at the idle boundary");
    assert_eq!(rules.allow, vec!["Bash".to_string()]);
    assert_eq!(
        rules.deny,
        vec!["Bash(git push)".to_string(), "Write".to_string()]
    );
    assert!(!d.state.rules_dirty);
}

#[test]
fn always_allow_for_an_mcp_tool_saves_a_rule_that_names_its_server_and_never_the_bare_name() {
    let dir = tempfile::tempdir().unwrap();
    let (root, home) = project(dir.path());
    let mut d = permission_driver(&root, "user q\npermission-mcp srv Bash {}\nend\n");
    with_places(&mut d, &root, &home);
    d.advance(2);
    d.event(key(KeyCode::Char('a')));
    assert!(matches!(
        d.kernel.answers.last(),
        Some(UiResponse::Permission {
            choice: PermissionChoice::AllowSession,
            ..
        })
    ));
    let written =
        std::fs::read_to_string(root.join(".claude").join("settings.local.json")).unwrap();
    assert_eq!(
        written,
        "{\"permissions\":{\"allow\":[\"mcp__srv__Bash\"]}}\n"
    );
    assert_eq!(
        d.state.session_rules.allow,
        vec!["mcp__srv__Bash".to_string()]
    );
    d.advance(1);
    assert!(!d.state.is_generating());
    let rules = d
        .kernel
        .rule_updates
        .last()
        .expect("rules imported at the idle boundary");
    assert_eq!(rules.allow, vec!["mcp__srv__Bash".to_string()]);
}

#[test]
fn always_allow_for_an_mcp_tool_whose_names_would_read_as_a_wider_rule_saves_nothing() {
    for script in [
        "user q\npermission-mcp srv get_* {}\nend\n",
        "user q\npermission-mcp a__b c {}\nend\n",
        "user q\npermission-mcp a b__c {}\nend\n",
        "user q\npermission-mcp srv_ _x {}\nend\n",
        "user q\npermission-mcp srv Bash(x) {}\nend\n",
        "user q\npermission-mcp my.server tool {}\nend\n",
        "user q\npermission-mcp srv tool.v2 {}\nend\n",
        "user q\npermission-mcp a-very-long-server-name-for-tests tool-with-a-long-name-xyz {}\nend\n",
    ] {
        let dir = tempfile::tempdir().unwrap();
        let (root, home) = project(dir.path());
        let mut d = permission_driver(&root, script);
        with_places(&mut d, &root, &home);
        d.advance(2);
        d.event(key(KeyCode::Char('a')));
        assert!(
            !root.join(".claude").join("settings.local.json").exists(),
            "{script}"
        );
        assert!(d.state.session_rules.allow.is_empty(), "{script}");
        d.advance(1);
        assert!(
            d.kernel.rule_updates.iter().all(|r| r.allow.is_empty()),
            "{script}"
        );
    }
}

#[test]
fn settings_rewrite_keeps_other_keys_in_order_and_skips_a_rule_already_there() {
    let out = settings::rewrite_with_allow(
        Some(r#"{"model":"x","permissions":{"deny":["Y"],"allow":["Read"]},"z":[1, 2]}"#),
        "Bash",
    )
    .unwrap();
    assert_eq!(
        out,
        "{\"model\":\"x\",\"permissions\":{\"deny\":[\"Y\"],\"allow\":[\"Read\",\"Bash\"]},\"z\":[1, 2]}\n"
    );
    let again = settings::rewrite_with_allow(Some(&out), "Bash").unwrap();
    assert_eq!(again, out);
    let fresh = settings::rewrite_with_allow(Some(r#"{"a":1}"#), "Bash").unwrap();
    assert_eq!(fresh, "{\"a\":1,\"permissions\":{\"allow\":[\"Bash\"]}}\n");
    assert!(settings::rewrite_with_allow(Some("[1]"), "Bash").is_err());
    assert!(settings::rewrite_with_allow(Some("{oops"), "Bash").is_err());
}

#[test]
fn settings_outside_a_project_go_to_the_user_file() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("home");
    let places = PermissionPlaces::discover(&dir.path().join("nowhere"), Some(home.clone()));
    let path = settings::add_allow_rule(&places, "Read").unwrap();
    assert_eq!(path, home.join(".claude/settings.json"));
    assert_eq!(places.load().allow, vec!["Read".to_string()]);
}

fn long_args(n: usize) -> String {
    (1..=n)
        .map(|i| format!("line {i}"))
        .collect::<Vec<_>>()
        .join("\\n")
}

#[test]
fn permission_arguments_page_with_left_and_right_when_expanded() {
    let dir = tempfile::tempdir().unwrap();
    let script = format!("user q\npermission Bash {}\nend\n", long_args(40));
    let mut d = permission_driver(dir.path(), &script);
    d.advance(2);
    let folded = dialog_text(&d);
    assert!(
        folded
            .iter()
            .any(|l| l.contains("tab to show all 40 lines"))
    );
    d.event(key(KeyCode::Tab));
    let first = dialog_text(&d);
    assert!(first.len() <= 23, "{first:#?}");
    let hint = first
        .iter()
        .find(|l| l.contains("←/→ page · tab to show less"))
        .unwrap_or_else(|| panic!("{first:#?}"))
        .clone();
    assert!(hint.contains("1–"), "{hint}");
    assert!(hint.contains("/40"), "{hint}");
    d.event(key(KeyCode::Right));
    let second = dialog_text(&d);
    assert!(!second.iter().any(|l| l.contains("line 1 ")));
    let hint2 = second.iter().find(|l| l.contains("←/→ page")).unwrap();
    assert!(!hint2.contains("1–"), "{hint2}");
    d.event(key(KeyCode::Left));
    assert_eq!(dialog_text(&d), first);
    d.event(key(KeyCode::Tab));
    assert_eq!(dialog_text(&d), folded);
}

#[test]
fn permission_box_too_short_shows_arguments_only_then_asks_for_a_resize() {
    let dir = tempfile::tempdir().unwrap();
    let script = format!("user q\npermission Bash {}\nend\n", long_args(30));
    let mut d = Driver::new(&script, 80, 8, dir.path());
    d.advance(2);
    let folded = dialog_text(&d);
    assert!(folded.len() <= 7, "{folded:#?}");
    d.event(key(KeyCode::Tab));
    let args_only = dialog_text(&d);
    assert!(
        args_only.iter().any(|l| l.contains("←/→ page · tab back")),
        "{args_only:#?}"
    );
    assert!(!args_only.iter().any(|l| l.contains("Permission required")));
    d.event(key(KeyCode::Char('y')));
    assert!(
        d.state.dialog.is_some(),
        "no answer from the arguments page"
    );
    d.event(key(KeyCode::Tab));
    let mut d = Driver::new(&script, 80, 3, dir.path());
    d.advance(2);
    assert_eq!(dialog_text(&d), vec!["Resize or tab to read".to_string()]);
}

#[test]
fn long_answers_wrap_under_their_key() {
    let dir = tempfile::tempdir().unwrap();
    let (root, home) = project(dir.path());
    let mut d = Driver::new(
        "user q\npermission mcp__server__a_very_long_tool_name {}\nend\n",
        30,
        24,
        &root,
    );
    with_places(&mut d, &root, &home);
    d.advance(2);
    let lines = dialog_text(&d);
    let at = lines
        .iter()
        .position(|l| l.contains("[a] Yes, and"))
        .unwrap();
    assert!(lines[at + 1].starts_with("│       "), "{lines:#?}");
}

#[test]
fn title_says_needs_input_while_a_box_waits() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = permission_driver(dir.path(), "user q\npermission Bash {}\nend\n");
    d.advance(1);
    assert_eq!(title_phase(&d.state), title::Phase::Working);
    d.advance(1);
    assert_eq!(title_phase(&d.state), title::Phase::ActionRequired);
    d.event(key(KeyCode::Char('y')));
    assert_eq!(title_phase(&d.state), title::Phase::Working);
    assert_eq!(
        title::compose("proj", title::Phase::ActionRequired),
        "● metacodes proj"
    );
}

const PREVIEW: &str = r#"ask [{"question":"Pick a layout","header":"Layout","multi":false,"options":[{"label":"Grid","description":"","preview":"a\nb\nc\nd\ne\nf\ng\nh"},{"label":"List","description":"","preview":""}]}]"#;

#[test]
fn ask_preview_sits_beside_the_options_and_takes_notes() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(&format!("user q\n{PREVIEW}\nend\n"), 80, 24, dir.path());
    d.advance(2);
    let lines = dialog_text(&d);
    let grid = lines.iter().find(|l| l.contains("❯ 1. Grid")).unwrap();
    assert!(grid.contains("┌"), "{lines:#?}");
    let before = &grid[..grid.find('┌').unwrap()];
    assert_eq!(unicode_width::UnicodeWidthStr::width(before), 34);
    assert!(lines.iter().any(|l| l.contains("├── ✂ ── 2 lines hidden ")));
    assert!(
        lines
            .iter()
            .any(|l| l.contains("Notes: press n to add notes"))
    );
    assert!(
        lines
            .iter()
            .any(|l| l == "Enter to select · ↑/↓ to navigate · n to add notes · Esc to cancel")
    );
    d.event(key(KeyCode::Char('n')));
    let editing = dialog_text(&d);
    assert!(
        editing
            .iter()
            .any(|l| l.contains("Add notes on this design…"))
    );
    assert!(
        editing
            .iter()
            .any(|l| l == "ctrl+g to edit in $EDITOR · Esc to cancel")
    );
    for c in "wide".chars() {
        d.event(key(KeyCode::Char(c)));
    }
    d.event(Event::Paste(" gaps".into()));
    d.event(key(KeyCode::Esc));
    assert!(d.state.dialog.is_some(), "Esc leaves the note first");
    let lines = dialog_text(&d);
    assert!(
        lines.iter().any(|l| l.contains("Notes: wide gaps")),
        "{lines:#?}"
    );
    d.event(key(KeyCode::Down));
    assert!(!dialog_text(&d).iter().any(|l| l.contains("┌")));
    d.event(key(KeyCode::Up));
    d.event(key(KeyCode::Enter));
    assert_eq!(
        d.kernel.answers.last(),
        Some(&UiResponse::Answers(vec![vec![
            "Grid\nNotes: wide gaps".into()
        ]]))
    );
}

fn questions(n: usize) -> String {
    let qs: Vec<String> = (1..=n)
        .map(|i| {
            format!(
                r#"{{"question":"Question {i}?","header":"Header {i}","multi":false,"options":[{{"label":"A{i}","description":"","preview":""}},{{"label":"B{i}","description":"","preview":""}}]}}"#
            )
        })
        .collect();
    format!("ask [{}]", qs.join(","))
}

#[test]
fn ask_navigation_turns_compact_when_the_chips_do_not_fit() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("user q\n{}\nend\n", questions(6)),
        60,
        24,
        dir.path(),
    );
    d.advance(2);
    assert_eq!(dialog_text(&d)[0], "←  ☐ Header 1  (1/6)  ✔ Submit  →");
    d.event(key(KeyCode::Char('2')));
    assert_eq!(dialog_text(&d)[0], "←  ☐ Header 2  (2/6)  ✔ Submit  →");
    d.event(key(KeyCode::Left));
    assert_eq!(dialog_text(&d)[0], "←  ☒ Header 1  (1/6)  ✔ Submit  →");
    let mut d = Driver::new(
        &format!("user q\n{}\nend\n", questions(2)),
        80,
        24,
        dir.path(),
    );
    d.advance(2);
    assert_eq!(dialog_text(&d)[0], "←  ☐ Header 1  ☐ Header 2  ✔ Submit  →");
}

#[test]
fn ask_submit_page_warns_about_unanswered_questions_and_cancel_goes_back() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("user q\n{}\nend\n", questions(2)),
        80,
        24,
        dir.path(),
    );
    d.advance(2);
    d.event(key(KeyCode::Right));
    d.event(key(KeyCode::Right));
    let lines = dialog_text(&d);
    assert_eq!(
        lines,
        vec![
            "←  ☐ Header 1  ☐ Header 2  ✔ Submit  →".to_string(),
            "Review your answers".to_string(),
            "⚠ You have not answered all questions".to_string(),
            "Ready to submit your answers?".to_string(),
            "❯ 1. Submit answers".to_string(),
            "  2. Cancel".to_string(),
            "─".repeat(80),
            "Enter to select · ↑/↓ to navigate · Esc to cancel".to_string(),
        ]
    );
    d.event(key(KeyCode::Char('x')));
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    let Some(Dialog::Ask(a)) = &d.state.dialog else {
        panic!("closed")
    };
    assert_eq!(a.view, 1);
    d.event(key(KeyCode::Char('2')));
    d.event(key(KeyCode::Up));
    let lines = dialog_text(&d);
    assert!(lines.iter().any(|l| l == "❯ 1. Submit answers"));
    assert!(
        lines.iter().any(|l| l.contains("⚠")),
        "question 1 is still unanswered"
    );
    d.event(key(KeyCode::Enter));
    assert_eq!(
        d.kernel.answers.last(),
        Some(&UiResponse::Answers(vec![
            vec!["A1".into()],
            vec!["B2".into()]
        ]))
    );
}

#[test]
fn ask_paste_goes_into_the_free_text_answer_only() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("user q\n{}\nend\n", questions(1)),
        80,
        24,
        dir.path(),
    );
    d.state.answer_timing = Timing::INTERACTIVE;
    d.advance(2);
    advance_clock(&mut d, ms(500));
    d.event(Event::Paste("1".into()));
    assert!(d.state.dialog.is_some());
    let Some(Dialog::Ask(a)) = &d.state.dialog else {
        panic!()
    };
    assert_eq!(a.state().selected, 0);
    assert!(!d.state.gate.is_open());
    let Some(Dialog::Ask(a)) = &mut d.state.dialog else {
        panic!()
    };
    a.states[0].selected = 2;
    d.event(Event::Paste("two\nlines".into()));
    let Some(Dialog::Ask(a)) = &d.state.dialog else {
        panic!()
    };
    assert_eq!(a.states[0].other, "two lines");
}

#[test]
fn an_input_method_burst_types_into_other_and_answers_nothing_elsewhere() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        &format!("user q\n{}\nend\n", questions(1)),
        80,
        24,
        dir.path(),
    );
    d.state.answer_timing = Timing::INTERACTIVE;
    d.advance(2);
    advance_clock(&mut d, ms(500));
    for c in ['1', '2'] {
        d.event(key(KeyCode::Char(c)));
        advance_clock(&mut d, ms(1));
    }
    advance_clock(&mut d, ms(50));
    d.event(Event::Tick);
    let Some(Dialog::Ask(a)) = &mut d.state.dialog else {
        panic!("a burst answered the question")
    };
    assert_eq!(a.state().selected, 0);
    a.states[0].selected = 2;
    advance_clock(&mut d, ms(1));
    for c in ['你', '好', '世', '界'] {
        d.event(key(KeyCode::Char(c)));
        advance_clock(&mut d, ms(1));
    }
    advance_clock(&mut d, ms(50));
    d.event(Event::Tick);
    let Some(Dialog::Ask(a)) = &d.state.dialog else {
        panic!()
    };
    assert_eq!(a.states[0].other, "你好世界");
    assert!(d.kernel.answers.is_empty());
}

#[test]
fn arguments_fold_only_past_ten_lines() {
    let dir = tempfile::tempdir().unwrap();
    for (n, folds) in [(10, false), (11, true)] {
        let script = format!("user q\npermission Bash {}\nend\n", long_args(n));
        let mut d = permission_driver(dir.path(), &script);
        d.advance(2);
        let text = dialog_text(&d).join("\n");
        assert_eq!(
            text.contains(&format!("tab to show all {n} lines")),
            folds,
            "{text}"
        );
        assert!(text.contains("line 10"), "{text}");
        assert!(!text.contains("line 11"), "{text}");
    }
}

#[test]
fn resizing_the_window_closes_the_gate_again() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = permission_driver(
        dir.path(),
        "user q\npermission Bash {\"command\":\"ls\"}\nend\n",
    );
    d.state.answer_timing = Timing::INTERACTIVE;
    d.advance(2);
    advance_clock(&mut d, ms(450));
    d.event(Event::Resize(100, 30));
    d.event(key(KeyCode::Char('y')));
    advance_clock(&mut d, ms(20));
    d.event(Event::Tick);
    assert!(
        d.state.dialog.is_some(),
        "the resize reopened the quiet wait"
    );
    advance_clock(&mut d, ms(450));
    d.event(key(KeyCode::Char('y')));
    advance_clock(&mut d, ms(20));
    d.event(Event::Tick);
    assert!(d.state.dialog.is_none());
}

fn permission_with(responses: &str) -> metacodes_tui::kernel::event::PermissionRequest {
    let json = format!(
        r#"{{"type":"permission","request_id":"r1","policy_generation":7,"tool":{{"name":"Write"}},"candidate":{{"rule_id":"rule-1"}},"responses":{responses}}}"#
    );
    match UiRequest::decode(&json).expect("decode") {
        UiRequest::Permission(request) => *request,
        other => panic!("expected a permission request, got {other:?}"),
    }
}

fn write_request(named: &str, target: &str) -> UiRequest {
    let json = serde_json::json!({
        "type": "permission",
        "request_id": "r1",
        "policy_generation": 7,
        "tool": {"namespace": "builtin", "name": "Write"},
        "arguments_json": serde_json::json!({"file_path": named, "content": "new"}).to_string(),
        "candidate": {"rule_id": "rule-1", "scope": "file_target", "target": target},
        "responses": ["allow_once", "deny_once", "deny_session"],
    });
    UiRequest::decode(&json.to_string()).expect("decode")
}

#[test]
fn the_permission_box_names_the_file_a_link_really_writes_and_says_when_it_is_outside() {
    let root = tempfile::tempdir().unwrap();
    let workspace = root.path().join("ws");
    let outside = root.path().join("elsewhere");
    std::fs::create_dir_all(&workspace).unwrap();
    std::fs::create_dir_all(&outside).unwrap();
    let workspace = std::fs::canonicalize(&workspace).unwrap();
    let outside = std::fs::canonicalize(&outside).unwrap();
    let path = |p: &Path| p.display().to_string();
    let squeeze = |text: &str| -> String {
        text.chars()
            .filter(|c| !c.is_whitespace() && *c != '│')
            .collect()
    };
    let shown = |named: &Path, target: &Path| -> String {
        let mut d = Driver::new("", 120, 40, &workspace);
        d.event(Event::Kernel(metacodes_tui::kernel::KernelMsg::UiRequest(
            write_request(&path(named), &path(target)),
        )));
        assert!(d.state.dialog.is_some(), "no permission box");
        squeeze(&dialog_text(&d).concat())
    };

    let victim = outside.join("victim.txt");
    let drawn = shown(&workspace.join("link-out.txt"), &victim);
    let expected = format!("Actual file (outside the workspace): {}", path(&victim));
    assert!(drawn.contains(&squeeze(&expected)), "{drawn}");

    let real_in = workspace.join("real-in.txt");
    let drawn = shown(&workspace.join("link-in.txt"), &real_in);
    let expected = format!("Actual file: {}", path(&real_in));
    assert!(drawn.contains(&squeeze(&expected)), "{drawn}");
    assert!(!drawn.contains("outsidetheworkspace"), "{drawn}");

    let plain = workspace.join("plain.txt");
    let drawn = shown(&plain, &plain);
    assert!(drawn.contains("plain.txt"), "{drawn}");
    assert!(!drawn.contains("Actualfile"), "{drawn}");
    let drawn = shown(Path::new("plain.txt"), &plain);
    assert!(!drawn.contains("Actualfile"), "{drawn}");

    let odd = outside.join("bad\nname.txt");
    let drawn = shown(&workspace.join("link-odd.txt"), &odd);
    assert!(drawn.contains("bad\\nname.txt"), "{drawn}");
}

#[cfg(windows)]
#[test]
fn a_windows_path_spelled_with_the_verbatim_prefix_or_another_case_is_the_same_file() {
    let root = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 120, 40, root.path());
    d.state.info.cwd = r"C:\Work\ws".into();
    d.event(Event::Kernel(metacodes_tui::kernel::KernelMsg::UiRequest(
        write_request(r"\\?\c:\work\WS\note.txt", r"C:\Work\ws\note.txt"),
    )));
    let Some(Dialog::Permission(dialog)) = &d.state.dialog else {
        panic!("no permission box");
    };
    assert_eq!(dialog.location, None);
}

fn answer(choice: PermissionChoice) -> UiResponse {
    UiResponse::Permission {
        choice,
        request_id: "r1".into(),
        policy_generation: 7,
        rule_id: Some("rule-1".into()),
    }
}

#[test]
fn a_permission_request_with_tokens_this_build_does_not_know_still_opens_the_dialog() {
    let request = permission_with(r#"["allow_once","deny_once","ask_the_moon","deny_tool"]"#);
    assert_eq!(
        request.responses,
        vec![
            PermissionChoice::AllowOnce,
            PermissionChoice::DenyOnce,
            PermissionChoice::DenyTool
        ]
    );
}

#[test]
fn always_and_deny_for_the_session_answer_for_the_whole_tool_when_the_kernel_offers_it() {
    let request = permission_with(
        r#"["deny_once","deny_session","allow_once","allow_session","deny_tool","allow_tool"]"#,
    );
    let widened = |choice| match request.widen(answer(choice)) {
        UiResponse::Permission {
            choice, rule_id, ..
        } => (choice, rule_id),
        other => panic!("{other:?}"),
    };
    assert_eq!(
        widened(PermissionChoice::AllowSession),
        (PermissionChoice::AllowTool, None)
    );
    assert_eq!(
        widened(PermissionChoice::DenySession),
        (PermissionChoice::DenyTool, None)
    );
    assert_eq!(
        widened(PermissionChoice::AllowOnce),
        (PermissionChoice::AllowOnce, Some("rule-1".into()))
    );
    let encoded = request
        .widen(answer(PermissionChoice::DenySession))
        .encode()
        .unwrap();
    assert!(encoded.contains(r#""permission":"deny_tool""#), "{encoded}");
    assert!(!encoded.contains("rule_id"), "{encoded}");
}

#[test]
fn without_the_tool_tokens_the_session_answers_keep_their_rule() {
    let request = permission_with(r#"["deny_once","deny_session","allow_once","allow_session"]"#);
    assert_eq!(
        request.widen(answer(PermissionChoice::AllowSession)),
        answer(PermissionChoice::AllowSession)
    );
    assert_eq!(
        request.widen(answer(PermissionChoice::DenySession)),
        answer(PermissionChoice::DenySession)
    );
}
