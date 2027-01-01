use std::path::Path;

use crate::common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::attach;
use metacodes_tui::app::calls::Ask;
use metacodes_tui::app::gate::Timing;
use metacodes_tui::app::run::RunOptions;
use metacodes_tui::app::run::prepare_state;
use metacodes_tui::app::settings::CliPermissions;
use metacodes_tui::app::startup::SuggestionGit;
use metacodes_tui::kernel::OpenTarget;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::SessionListQuery;
use metacodes_tui::kernel::event::SavedBlock;
use metacodes_tui::kernel::event::SavedMessage;
use metacodes_tui::kernel::fake_share::Bound;
use metacodes_tui::kernel::fake_share::Disk;
use metacodes_tui::kernel::share::OpenRefusal;
use metacodes_tui::kernel::share::mark_denied;
use metacodes_tui::kernel::share::refusal_detail;

const FIRST: &str = "aaaa00000000000000000001";
const SECOND: &str = "bbbb00000000000000000002";
const LIST: &str = "Resume a session";
const TOO_LARGE: &str = "CoreError: core error: TranscriptTooLarge";
const TOO_LARGE_SAID: &str =
    "it is larger than metacodes can load (CoreError: core error: TranscriptTooLarge)";

const REASONS: [(&str, &str); 7] = [
    (
        "CoreError: core error: SyntaxError",
        "its saved file is damaged",
    ),
    (
        "CoreError: core error: InvalidTranscript",
        "its saved file is damaged",
    ),
    (TOO_LARGE, "it is larger than metacodes can load"),
    (
        "CoreError: core error: AccessDenied",
        "no permission to read or write its saved files",
    ),
    (
        "InvalidArgument: session_not_found",
        "session not found, or it cannot be read; check permissions",
    ),
    (
        "UnsupportedTranscriptFormat: saved session uses format_version 2",
        "it was saved by a newer version; update metacodes to open it",
    ),
    (
        "CoreError: core error: SessionLockFailed",
        "CoreError: core error: SessionLockFailed",
    ),
];

fn press(d: &mut Driver, code: KeyCode) {
    d.event(Event::Key(KeyEvent::new(code, KeyModifiers::NONE)));
}

fn types(d: &mut Driver, text: &str) {
    for c in text.chars() {
        press(d, KeyCode::Char(c));
    }
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    press(d, KeyCode::Enter);
}

fn flat(d: &Driver) -> String {
    d.rows()
        .join(" ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

#[track_caller]
fn shows(d: &Driver, text: &str) {
    assert!(
        flat(d).contains(text),
        "{text:?} not in\n{}",
        d.rows().join("\n")
    );
}

#[track_caller]
fn hides(d: &Driver, text: &str) {
    assert!(
        !flat(d).contains(text),
        "{text:?} in\n{}",
        d.rows().join("\n")
    );
}

fn said(role: &str, text: &str) -> SavedMessage {
    SavedMessage {
        role: role.into(),
        origin: "participant".into(),
        blocks: vec![SavedBlock {
            kind: "text".into(),
            text: text.into(),
            ..Default::default()
        }],
        ..Default::default()
    }
}

fn conversation(of: &str) -> Vec<SavedMessage> {
    vec![
        said("user", &format!("{of} question")),
        said("assistant", &format!("{of} answer")),
    ]
}

fn driver(sharing: bool, titles: [&str; 2]) -> Driver {
    driver_with("", sharing, titles)
}

fn driver_with(script: &str, sharing: bool, titles: [&str; 2]) -> Driver {
    let mut d = Driver::new(script, 100, 30, Path::new("/work/project"));
    d.kernel.share.on = sharing;
    d.state.share.on = sharing;
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {"session_id": FIRST, "title": titles[0], "auto_title": titles[0], "message_count": 2, "last_modified_ns": 5},
                {"session_id": SECOND, "title": titles[1], "auto_title": titles[1], "message_count": 2, "last_modified_ns": 4},
            ]
        })
        .to_string(),
    );
    for (id, name) in [(FIRST, "first"), (SECOND, "second")] {
        d.kernel
            .share
            .disk
            .insert(id.into(), Disk::new(conversation(name)));
        d.kernel
            .saved_sessions
            .insert(id.into(), conversation(name));
    }
    d
}

fn options() -> RunOptions {
    RunOptions {
        auto_interval: None,
        probe_kitty: false,
        debug_keys: true,
        verbose: false,
        state_dir: None,
        sessions_dir: None,
        state_root: None,
        preview: 0,
        no_theme: true,
        cli_permissions: CliPermissions::default(),
        add_dirs: Vec::new(),
        newline: None,
        first_choice_allowed: false,
        recovered: None,
    }
}

fn started_with_the_list(sharing: bool) -> Driver {
    let mut d = driver(sharing, ["first work", "second work"]);
    d.kernel.open_resume_picker = true;
    let mut state = prepare_state(
        &mut d.kernel,
        &options(),
        100,
        30,
        &mut SuggestionGit::off(),
    );
    state.debug_keys = true;
    state.answer_timing = Timing::IMMEDIATE;
    state.share.on = sharing;
    d.state = state;
    d
}

fn fails_to_open(d: &mut Driver, why: &str) {
    d.kernel
        .share
        .open_refusals
        .push_back(OpenRefusal::Failed(why.into()));
}

fn named_at_startup(d: &mut Driver) {
    d.kernel.share.bound = Bound::None {
        viewing: FIRST.into(),
    };
    d.kernel.resume_id = Some(FIRST.into());
    let fx = attach::start_up(
        &mut d.state,
        OpenTarget {
            id: FIRST.into(),
            line: "/resume first work".into(),
            title: Some("first work".into()),
            untitled: false,
        },
    );
    d.apply_effects(fx);
    d.drain();
}

#[track_caller]
fn only_a_chosen_new_session_takes_messages(d: &mut Driver) {
    assert!(d.state.resume_picker.is_some(), "{}", flat(d));
    shows(d, LIST);
    types(d, "hello");
    press(d, KeyCode::Enter);
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    assert!(d.state.resume_picker.is_some(), "{}", flat(d));
    press(d, KeyCode::Esc);
    shows(d, LIST);
    press(d, KeyCode::Esc);
    hides(d, LIST);
    shows(d, "Started a new session.");
    assert_eq!(d.kernel.resume_id, None);
    send(d, "a fresh start");
    assert_eq!(d.kernel.inputs, vec!["a fresh start".to_string()]);
    assert_eq!(d.kernel.share.misuse, Vec::<String>::new());
}

#[test]
fn a_session_chosen_at_startup_that_does_not_open_brings_the_list_back_with_the_reason() {
    let mut d = started_with_the_list(true);
    fails_to_open(&mut d, TOO_LARGE);
    press(&mut d, KeyCode::Enter);
    shows(
        &d,
        &format!("Could not open 'first work': {TOO_LARGE_SAID}."),
    );
    shows(
        &d,
        "Press enter to open the selected session, or esc to start a new one.",
    );
    only_a_chosen_new_session_takes_messages(&mut d);

    let mut d = started_with_the_list(false);
    d.kernel.saved_sessions.clear();
    press(&mut d, KeyCode::Enter);
    shows(
        &d,
        "Could not open 'first work': session not found, or it cannot be read; check permissions.",
    );
    only_a_chosen_new_session_takes_messages(&mut d);
}

#[test]
fn a_session_named_at_startup_that_does_not_open_leads_to_the_list_with_the_reason() {
    for case in ["too_large", "deleted", "missing"] {
        let mut d = driver(true, ["first work", "second work"]);
        match case {
            "deleted" => {
                d.kernel.share.disk.remove(FIRST);
            }
            "missing" => {
                d.kernel.share.unreachable = true;
            }
            _ => {
                fails_to_open(&mut d, TOO_LARGE);
            }
        }
        named_at_startup(&mut d);
        shows(&d, "Could not open 'first work': ");
        match case {
            "deleted" => {
                shows(&d, "this session was deleted in another app.");
                hides(&d, "check permissions");
            }
            "missing" => {
                shows(
                    &d,
                    "session not found, or it cannot be read; check permissions.",
                );
                hides(&d, "deleted");
            }
            _ => {
                shows(&d, TOO_LARGE_SAID);
            }
        }
        only_a_chosen_new_session_takes_messages(&mut d);
    }
}

#[test]
fn resuming_a_session_deleted_elsewhere_says_it_was_deleted() {
    let mut d = driver(true, ["first work", "second work"]);
    d.kernel.resume_id = Some(SECOND.into());
    d.kernel.history = conversation("second");
    metacodes_tui::app::replay(&mut d.state, &conversation("second"));
    send(&mut d, "/resume");
    d.kernel.share.disk.remove(FIRST);
    press(&mut d, KeyCode::Enter);
    shows(
        &d,
        "Could not open 'first work': this session was deleted in another app. You are still in the session you had open.",
    );
    hides(&d, "check permissions");
}

#[test]
fn an_answer_that_is_no_list_still_waits_for_a_choice_at_startup() {
    let mut d = started_with_the_list(true);
    d.state.resume_picker = None;
    d.event(Event::KernelReply {
        ask: Ask::SessionsQuery(SessionListQuery::default()),
        result: Ok(Reply::Done),
    });
    shows(&d, "Could not list saved sessions: no session list.");
    shows(
        &d,
        "Press enter to try again, or esc to start a new session.",
    );
    press(&mut d, KeyCode::Enter);
    shows(&d, "first work");
    only_a_chosen_new_session_takes_messages(&mut d);
}

#[test]
fn another_session_can_be_chosen_after_one_did_not_open() {
    for named in [false, true] {
        let mut d = if named {
            let mut d = driver(true, ["first work", "second work"]);
            fails_to_open(&mut d, TOO_LARGE);
            named_at_startup(&mut d);
            d
        } else {
            let mut d = started_with_the_list(true);
            fails_to_open(&mut d, TOO_LARGE);
            press(&mut d, KeyCode::Enter);
            d
        };
        let picker = d.state.resume_picker.as_ref().expect("the list");
        assert_eq!(picker.sessions[picker.sel].session_id, FIRST);
        press(&mut d, KeyCode::Down);
        shows(&d, "Could not open 'first work': ");
        fails_to_open(&mut d, "CoreError: core error: SyntaxError");
        press(&mut d, KeyCode::Enter);
        shows(
            &d,
            "Could not open 'second work': its saved file is damaged",
        );
        hides(&d, "Could not open 'first work'");
        let picker = d.state.resume_picker.as_ref().expect("the list");
        assert_eq!(picker.sessions[picker.sel].session_id, SECOND);
        press(&mut d, KeyCode::Enter);
        hides(&d, LIST);
        shows(&d, "second answer");
        send(&mut d, "go on");
        assert_eq!(d.kernel.inputs, vec!["go on".to_string()]);
        assert_eq!(d.kernel.resume_id.as_deref(), Some(SECOND));
        assert_eq!(d.kernel.share.misuse, Vec::<String>::new());
    }
}

#[test]
fn esc_while_a_session_from_the_startup_list_opens_goes_back_to_the_list() {
    let mut d = started_with_the_list(true);
    d.kernel.share.hold_jobs = true;
    press(&mut d, KeyCode::Enter);
    hides(&d, LIST);
    press(&mut d, KeyCode::Esc);
    shows(&d, LIST);
    d.kernel.share.hold_jobs = false;
    while d.kernel.finish_held_job() {
        d.drain();
    }
    assert_eq!(d.kernel.still_open(), 0);
    only_a_chosen_new_session_takes_messages(&mut d);
}

#[test]
fn a_wakeup_waits_until_a_session_is_chosen_at_startup() {
    for sharing in [false, true] {
        let mut d = started_with_the_list(sharing);
        d.state.cron_poll = true;
        d.kernel.due.push("check the build".into());
        for _ in 0..5 {
            d.state.clock += attach::HANDOFF_POLL;
            d.event(Event::Tick);
        }
        shows(&d, LIST);
        assert!(!d.state.is_generating(), "{sharing}");
        assert_eq!(d.kernel.inputs, Vec::<String>::new(), "{sharing}");
        press(&mut d, KeyCode::Esc);
        for _ in 0..5 {
            d.state.clock += attach::HANDOFF_POLL;
            d.event(Event::Tick);
        }
        assert_eq!(
            d.kernel.inputs,
            vec!["check the build".to_string()],
            "{sharing}"
        );
    }
}

#[test]
fn a_message_sent_while_the_startup_session_opens_waits_in_the_prompt_when_it_does_not_open() {
    let mut d = driver(true, ["first work", "second work"]);
    d.kernel.share.hold_jobs = true;
    named_at_startup(&mut d);
    send(&mut d, "for the first work");
    fails_to_open(&mut d, TOO_LARGE);
    d.kernel.share.hold_jobs = false;
    while d.kernel.finish_held_job() {
        d.drain();
    }
    shows(&d, LIST);
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
    press(&mut d, KeyCode::Esc);
    assert_eq!(d.state.composer.text(), "for the first work");
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
}

#[test]
fn esc_while_the_session_named_at_startup_opens_goes_to_the_list() {
    let mut d = driver(true, ["first work", "second work"]);
    d.kernel.share.hold_jobs = true;
    named_at_startup(&mut d);
    press(&mut d, KeyCode::Esc);
    shows(&d, LIST);
    hides(&d, "Started a new session.");
    d.state.clock += attach::VIEW_PROBE;
    d.event(Event::Tick);
    d.kernel.share.hold_jobs = false;
    while d.kernel.finish_held_job() {
        d.drain();
    }
    assert_eq!(d.kernel.still_open(), 0);
    press(&mut d, KeyCode::Enter);
    hides(&d, LIST);
    shows(&d, "first answer");
    send(&mut d, "go on");
    assert_eq!(d.kernel.inputs, vec!["go on".to_string()]);
    assert_eq!(d.kernel.resume_id.as_deref(), Some(FIRST));
    assert_eq!(d.kernel.share.misuse, Vec::<String>::new());
}

const REPLYING: &str = "assistant working\nend\nawait-input\nassistant next\nend\n";

fn replying_with_a_resume_waiting(sharing: bool, root: &Path) -> Driver {
    let mut d = driver_with(REPLYING, sharing, ["first work", "second work"]);
    d.state.state_root = Some(root.to_path_buf());
    d.kernel.resume_id = Some(SECOND.into());
    send(&mut d, "go");
    assert!(d.state.is_generating());
    send(&mut d, "/resume");
    press(&mut d, KeyCode::Enter);
    assert!(d.state.resume_picker.is_none());
    d
}

#[test]
fn messages_waiting_behind_a_resume_that_fails_go_back_to_the_prompt_in_order() {
    let pasted: String = (0..40).map(|n| format!("pasted line {n}\n")).collect();
    for sharing in [false, true] {
        let root = tempfile::tempdir().expect("state root");
        let mut d = replying_with_a_resume_waiting(sharing, root.path());
        d.event(Event::Paste("look at ".into()));
        d.event(Event::Paste(pasted.clone()));
        press(&mut d, KeyCode::Enter);
        send(&mut d, "!ls");
        send(&mut d, "then the tests");
        d.event(Event::Paste("half a thought".into()));
        d.kernel.saved_sessions.clear();
        fails_to_open(&mut d, TOO_LARGE);
        d.advance(2);
        d.event(Event::Tick);
        shows(&d, "Could not open 'first work': ");
        shows(&d, "You are still in the session you had open.");
        shows(
            &d,
            "What was waiting to be sent was not sent; it is back in the prompt.",
        );
        shows(&d, "!ls was cancelled");
        hides(&d, "can no longer be read");
        assert_eq!(d.kernel.inputs, vec!["go".to_string()], "{sharing}");
        assert!(d.state.queued.is_empty(), "{:#?}", d.state.queued);
        let draft = d.state.composer.text().to_string();
        assert!(draft.starts_with("look at [Pasted text #"), "{draft}");
        assert!(
            draft.ends_with("lines]\n\nthen the tests\nhalf a thought"),
            "{draft}"
        );
        press(&mut d, KeyCode::Enter);
        assert_eq!(d.kernel.inputs.len(), 2, "{sharing}");
        let sent = &d.kernel.inputs[1];
        assert!(sent.starts_with("look at pasted line 0\n"), "{sent}");
        assert!(sent.contains("pasted line 39"), "{sent}");
        assert!(sent.ends_with("then the tests\nhalf a thought"), "{sent}");
    }
}

#[test]
fn a_pasted_text_that_is_gone_is_named_when_the_message_comes_back() {
    let root = tempfile::tempdir().expect("state root");
    let mut d = replying_with_a_resume_waiting(true, root.path());
    let pasted: String = (0..40).map(|n| format!("pasted line {n}\n")).collect();
    d.event(Event::Paste(pasted));
    press(&mut d, KeyCode::Enter);
    std::fs::remove_dir_all(root.path().join("pastes")).expect("drop the pasted text");
    fails_to_open(&mut d, TOO_LARGE);
    d.advance(2);
    d.event(Event::Tick);
    shows(
        &d,
        "1 pasted text in it can no longer be read; paste it again.",
    );
    assert!(d.state.composer.text().starts_with("[Pasted text #"));
    assert_eq!(d.kernel.inputs, vec!["go".to_string()]);
}

#[test]
fn esc_while_the_waiting_resume_opens_gives_the_waiting_messages_back() {
    let root = tempfile::tempdir().expect("state root");
    let mut d = replying_with_a_resume_waiting(true, root.path());
    send(&mut d, "for the first work");
    d.kernel.share.hold_jobs = true;
    d.advance(2);
    d.event(Event::Tick);
    assert!(d.state.share.opening());
    press(&mut d, KeyCode::Esc);
    d.kernel.share.hold_jobs = false;
    while d.kernel.finish_held_job() {
        d.drain();
    }
    d.event(Event::Tick);
    assert_eq!(d.state.composer.text(), "for the first work");
    assert_eq!(d.kernel.inputs, vec!["go".to_string()]);
    assert_eq!(d.kernel.resume_id.as_deref(), Some(SECOND));
}

#[test]
fn a_resume_that_fails_during_a_session_says_so_and_the_session_goes_on() {
    for (engine, told) in REASONS {
        let mut d = driver(true, ["first work", "second work"]);
        d.kernel.resume_id = Some(SECOND.into());
        d.kernel.history = conversation("second");
        metacodes_tui::app::replay(&mut d.state, &conversation("second"));
        send(&mut d, "/resume");
        fails_to_open(&mut d, engine);
        press(&mut d, KeyCode::Enter);
        assert!(d.state.resume_picker.is_none(), "{engine}");
        shows(&d, &format!("Could not open 'first work': {told}"));
        if engine.contains("session_not_found") {
            hides(&d, engine);
        } else {
            shows(&d, engine);
        }
        shows(&d, "You are still in the session you had open.");
        shows(&d, "second answer");
        send(&mut d, "go on");
        assert_eq!(d.kernel.inputs, vec!["go on".to_string()]);
        assert_eq!(d.kernel.resume_id.as_deref(), Some(SECOND));
        assert_eq!(d.kernel.share.misuse, Vec::<String>::new());
    }
}

#[test]
fn a_session_that_may_not_be_read_names_the_directory_wherever_it_is_opened() {
    let dir = "/work/sessions/0001";
    let refused = "the saved sessions are there, but this process may not read them";
    for (engine, told) in [
        (refused, "no permission to read /work/sessions/0001"),
        (
            "core error: AccessDenied",
            "no permission to read or write /work/sessions/0001",
        ),
    ] {
        let detail = mark_denied(engine, dir);
        let status_line = format!("CoreError: {detail}");
        let shown = format!("Could not open 'first work': {told} (CoreError: {engine}).");

        let mut named = driver(true, ["first work", "second work"]);
        fails_to_open(&mut named, &status_line);
        named_at_startup(&mut named);

        let mut chosen = started_with_the_list(true);
        fails_to_open(&mut chosen, &status_line);
        press(&mut chosen, KeyCode::Enter);

        let mut during = driver(true, ["first work", "second work"]);
        during.kernel.resume_id = Some(SECOND.into());
        send(&mut during, "/resume");
        fails_to_open(&mut during, &status_line);
        press(&mut during, KeyCode::Enter);
        shows(&during, "You are still in the session you had open.");

        for d in [&named, &chosen, &during] {
            shows(d, &shown);
            hides(d, "session_access_denied");
        }
        only_a_chosen_new_session_takes_messages(&mut named);
        only_a_chosen_new_session_takes_messages(&mut chosen);

        assert_eq!(
            metacodes_tui::app::sessions::resume_failure("first work", &detail, &status_line),
            format!("error: cannot resume session 'first work': {told} ({engine})")
        );
    }
}

#[test]
fn a_long_directory_is_shown_whole_in_the_list() {
    let dir = format!(
        "/work/{}/{}",
        "0123456789abcdef".repeat(4),
        "long/".repeat(12)
    );
    let why = format!("CoreError: {}", mark_denied("refused", &dir));
    let whole = |d: &Driver| {
        let shown: String = d.rows().concat().split_whitespace().collect();
        assert!(
            shown.contains(&dir),
            "{dir} not in\n{}",
            d.rows().join("\n")
        );
    };
    let mut d = started_with_the_list(true);
    fails_to_open(&mut d, &why);
    press(&mut d, KeyCode::Enter);
    whole(&d);
    let mut d = started_with_the_list(true);
    d.state.resume_picker = None;
    d.event(Event::KernelReply {
        ask: Ask::SessionsQuery(SessionListQuery::default()),
        result: Err(why),
    });
    whole(&d);
}

#[test]
fn a_session_that_may_not_be_looked_for_says_so() {
    let mut d = started_with_the_list(true);
    d.kernel.share.denied = true;
    press(&mut d, KeyCode::Enter);
    shows(
        &d,
        "Could not open 'first work': no permission to read its saved files",
    );
    hides(&d, "session_access_denied");
    only_a_chosen_new_session_takes_messages(&mut d);
}

#[test]
fn a_session_list_that_may_not_be_read_names_the_directory() {
    let why = format!(
        "CoreError: {}",
        mark_denied("this process may not read them", "/work/sessions")
    );
    let told = "Could not list saved sessions: no permission to read /work/sessions.";
    for at_startup in [false, true] {
        let mut d = if at_startup {
            let mut d = started_with_the_list(true);
            d.state.resume_picker = None;
            d
        } else {
            driver(true, ["first work", "second work"])
        };
        d.event(Event::KernelReply {
            ask: Ask::SessionsQuery(SessionListQuery::default()),
            result: Err(why.clone()),
        });
        shows(&d, told);
        hides(&d, "session_access_denied");
        hides(&d, "CoreError");
        assert_eq!(d.state.resume_picker.is_some(), at_startup);
    }
}

#[test]
fn a_session_the_engine_cannot_find_is_told_without_its_words() {
    let engine = "no saved session with this id in this directory";
    let status_line = format!("InvalidArgument: {engine}");
    let told =
        "Could not open 'first work': session not found, or it cannot be read; check permissions.";

    let mut named = driver(true, ["first work", "second work"]);
    fails_to_open(&mut named, &status_line);
    named_at_startup(&mut named);

    let mut chosen = started_with_the_list(true);
    fails_to_open(&mut chosen, &status_line);
    press(&mut chosen, KeyCode::Enter);

    let mut during = driver(true, ["first work", "second work"]);
    during.kernel.resume_id = Some(SECOND.into());
    send(&mut during, "/resume");
    fails_to_open(&mut during, &status_line);
    press(&mut during, KeyCode::Enter);
    shows(&during, "You are still in the session you had open.");

    for d in [&named, &chosen, &during] {
        shows(d, told);
        hides(d, engine);
        hides(d, "InvalidArgument");
    }

    assert_eq!(
        metacodes_tui::app::sessions::resume_failure("first work", engine, &status_line),
        "error: cannot resume session 'first work': session not found, or it cannot be read; check permissions"
    );
}

#[test]
fn titles_and_reasons_are_cleaned_before_they_are_shown() {
    let title = "bad\u{1b}]0;pwn\u{7}\u{1b}[31m\u{202e}title";
    let engine = "CoreError: \u{1b}]0;pwn\u{7}\u{9b}2J/work/\u{202e}dir";
    for at_startup in [false, true] {
        let mut d = driver(true, [title, "second work"]);
        if at_startup {
            fails_to_open(&mut d, engine);
            named_at_startup(&mut d);
            shows(&d, "Could not open 'first work': CoreError: ");
        } else {
            send(&mut d, "/resume");
            fails_to_open(&mut d, engine);
            press(&mut d, KeyCode::Enter);
            shows(&d, "Could not open 'badtitle': CoreError: ");
        }
        shows(&d, "/work/dir");
        let shown = d.rows().join("\n");
        for raw in ['\u{1b}', '\u{7}', '\u{9b}', '\u{202e}'] {
            assert!(!shown.contains(raw), "{raw:?} in {shown:?}");
        }
    }
}

#[test]
fn a_long_list_keeps_the_failed_session_and_the_reason_on_a_small_screen() {
    let mut d = driver(true, ["first work", "second work"]);
    let sessions: Vec<_> = (0..40)
        .map(|n| {
            let id = if n == 30 {
                FIRST.to_string()
            } else {
                format!("cccc{n:020x}")
            };
            serde_json::json!({"session_id": id, "title": format!("work {n}"), "message_count": 2, "last_modified_ns": 100 - n})
        })
        .collect();
    d.kernel.sessions_json =
        Some(serde_json::json!({"project_dir": "/p", "sessions": sessions}).to_string());
    d.state.width = 60;
    d.state.height = 20;
    fails_to_open(&mut d, TOO_LARGE);
    named_at_startup(&mut d);
    shows(&d, "Could not open 'first work': ");
    shows(&d, "or esc to start a new one.");
    let rows = d.rows();
    assert!(
        rows.iter().any(|r| r.contains("❯ work 30")),
        "{}",
        rows.join("\n")
    );
    for _ in 0..9 {
        press(&mut d, KeyCode::Down);
    }
    let rows = d.rows();
    assert!(
        rows.iter().any(|r| r.contains("❯ work 39")),
        "{}",
        rows.join("\n")
    );
}

#[test]
fn opening_an_unreadable_session_from_list_or_after_resolving_shows_permission_denied() {
    let denied_json = serde_json::json!({
        "error": "transcript_unreadable",
        "session_id": FIRST,
        "cause": "AccessDenied",
    })
    .to_string();
    let marked = refusal_detail(
        &denied_json,
        "the saved session cannot be read: permission denied".into(),
    );
    let share_status = format!("CoreError: {marked}");
    let expected = "Could not open 'first work': no permission to read its saved files (CoreError: the saved session cannot be read: permission denied).";

    let mut resolved_at_startup = driver(true, ["first work", "second work"]);
    fails_to_open(&mut resolved_at_startup, &share_status);
    named_at_startup(&mut resolved_at_startup);

    let mut from_list_shared = started_with_the_list(true);
    fails_to_open(&mut from_list_shared, &share_status);
    press(&mut from_list_shared, KeyCode::Enter);

    let mut during_shared = driver(true, ["first work", "second work"]);
    during_shared.kernel.resume_id = Some(SECOND.into());
    send(&mut during_shared, "/resume");
    fails_to_open(&mut during_shared, &share_status);
    press(&mut during_shared, KeyCode::Enter);
    shows(&during_shared, "You are still in the session you had open.");

    for d in [&resolved_at_startup, &from_list_shared, &during_shared] {
        shows(d, expected);
        hides(d, "session not found");
        hides(d, "session_access_denied");
    }
    only_a_chosen_new_session_takes_messages(&mut resolved_at_startup);
    only_a_chosen_new_session_takes_messages(&mut from_list_shared);

    let mut from_list_unshared = started_with_the_list(false);
    from_list_unshared.state.resume_picker = None;
    from_list_unshared.event(Event::KernelReply {
        ask: Ask::Resume {
            id: FIRST.into(),
            line: "/resume first work".into(),
            title: Some("first work".into()),
            untitled: false,
        },
        result: Err("CoreError: core error: AccessDenied".into()),
    });
    shows(
        &from_list_unshared,
        "Could not open 'first work': no permission to read or write its saved files (CoreError: core error: AccessDenied).",
    );
    hides(&from_list_unshared, "session not found");
    hides(&from_list_unshared, "TranscriptNotFound");
}
