use std::path::Path;

use crate::common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::gate::Timing;
use metacodes_tui::app::load_failure::FailedStart;
use metacodes_tui::app::load_failure::Problem;
use metacodes_tui::app::load_failure::during_a_session;
use metacodes_tui::app::load_failure::in_words;
use metacodes_tui::app::run::RunOptions;
use metacodes_tui::app::run::prepare_state;
use metacodes_tui::app::sessions;
use metacodes_tui::app::settings::CliPermissions;
use metacodes_tui::app::startup::SuggestionGit;
use metacodes_tui::kernel::share::refusal_detail;
use metacodes_tui::kernel::share::split_denied;

const FIRST: &str = "aaaa00000000000000000001";
const SECOND: &str = "bbbb00000000000000000002";

fn press(d: &mut Driver, code: KeyCode) {
    d.event(Event::Key(KeyEvent::new(code, KeyModifiers::NONE)));
}

fn flat(d: &Driver) -> String {
    d.rows()
        .join(" ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn started_after(failed: FailedStart, listed: bool) -> Driver {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    d.kernel.sessions_json = listed.then(|| {
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {"session_id": FIRST, "title": "fix the build", "message_count": 2, "last_modified_ns": 5},
                {"session_id": SECOND, "title": "older notes", "message_count": 2, "last_modified_ns": 4},
            ]
        })
        .to_string()
    });
    d.kernel.failed_start = Some(failed);
    let options = RunOptions {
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
    };
    let mut state = prepare_state(&mut d.kernel, &options, 100, 30, &mut SuggestionGit::off());
    state.answer_timing = Timing::IMMEDIATE;
    d.state = state;
    d
}

fn unresolved(query: &str) -> FailedStart {
    FailedStart::Unresolved {
        query: query.into(),
        detail: format!(
            "error: --resume: no session matching '{query}' (2 sessions in this directory). Run --resume in a terminal to pick one."
        ),
    }
}

fn damaged() -> FailedStart {
    FailedStart::NotOpened {
        id: SECOND.into(),
        label: "older notes".into(),
        detail: "core error: SyntaxError".into(),
        status_line: "CoreError: core error: SyntaxError".into(),
    }
}

#[test]
fn a_title_that_matches_no_session_opens_the_list_with_what_comes_close() {
    for (query, prefilled, rows) in [("build", "build", 1), ("nothing like it", "", 2)] {
        let d = started_after(unresolved(query), true);
        let shown = flat(&d);
        assert!(
            shown.contains(&format!(
                "Could not open '{query}': no session matching '{query}' (2 sessions in this directory)."
            )),
            "{shown}"
        );
        assert!(!shown.contains("Run --resume in a terminal"), "{shown}");
        let picker = d.state.resume_picker.as_ref().expect("the list");
        assert_eq!(picker.query, prefilled);
        assert_eq!(picker.sessions.len(), rows);
    }
}

#[test]
fn a_title_that_several_sessions_share_opens_the_list() {
    let d = started_after(
        FailedStart::Unresolved {
            query: "fix the build".into(),
            detail: "error: --resume: 2 sessions match 'fix the build':\n  fix the build · 12-19 16:56\n  fix the build · 12-20 09:01".into(),
        },
        true,
    );
    let shown = flat(&d);
    assert!(
        shown.contains("Could not open 'fix the build': 2 sessions match 'fix the build'."),
        "{shown}"
    );
    assert_eq!(
        d.state.resume_picker.as_ref().map(|p| p.query.as_str()),
        Some("fix the build")
    );
}

#[test]
fn a_session_the_kernel_could_not_open_at_startup_is_selected_in_the_list() {
    let mut d = started_after(damaged(), true);
    let shown = flat(&d);
    assert!(
        shown.contains(
            "Could not open 'older notes': its saved file is damaged (core error: SyntaxError)."
        ),
        "{shown}"
    );
    let picker = d.state.resume_picker.as_ref().expect("the list");
    assert_eq!(picker.sessions[picker.sel].session_id, SECOND);
    press(&mut d, KeyCode::Esc);
    assert!(d.state.resume_picker.is_none());
    assert!(flat(&d).contains("Started a new session."));
}

#[test]
fn a_list_that_cannot_be_read_still_waits_for_a_choice() {
    let mut d = started_after(damaged(), false);
    let shown = flat(&d);
    assert!(shown.contains("Could not open 'older notes': "), "{shown}");
    assert!(
        shown.contains("Could not list saved sessions: Unsupported"),
        "{shown}"
    );
    press(&mut d, KeyCode::Char('h'));
    press(&mut d, KeyCode::Enter);
    assert!(d.state.resume_picker.is_some());
    assert_eq!(d.kernel.inputs, Vec::<String>::new());
}

#[test]
fn the_refusal_without_a_full_screen_says_why_and_keeps_the_engine_reason() {
    assert_eq!(
        damaged().refusal(),
        "error: cannot resume session 'older notes': its saved file is damaged (core error: SyntaxError)"
    );
    assert_eq!(
        sessions::resume_failure("a\u{1b}[31mb", "session is in use in MetaWork (pid 7)", ""),
        "error: cannot resume session 'ab': session is in use in MetaWork (pid 7)"
    );
    assert!(
        metacodes_tui::entry::start_refusal(metacodes_tui::app::run::NO_PICKER_HERE)
            .0
            .starts_with("error: --resume: ")
    );
}

#[test]
fn engine_reasons_map_to_the_problem_they_name() {
    for (line, problem) in [
        (
            "CoreError: core error: TranscriptLineTooLarge",
            Some(Problem::TooLarge),
        ),
        (
            "CoreError: core error: UnexpectedEndOfInput",
            Some(Problem::Damaged),
        ),
        ("CoreError: core error: InvalidMeta", Some(Problem::Damaged)),
        (
            "CoreError: core error: OpenFailed",
            Some(Problem::Unreadable),
        ),
        (
            "InvalidArgument: invalid argument: TranscriptNotFound",
            Some(Problem::Missing),
        ),
        (
            "InvalidArgument: no saved session with this id in this directory",
            Some(Problem::Missing),
        ),
        ("UnsupportedTranscriptFormat: upgrade", Some(Problem::Newer)),
        (
            "CoreError: core error: AccessDenied",
            Some(Problem::Denied(
                "no permission to read or write its saved files".into(),
            )),
        ),
        (
            "CoreError: refused [session_access_denied: C:\\old [1]\\SyntaxError]",
            Some(Problem::Denied(
                "no permission to read C:\\old [1]\\SyntaxError".into(),
            )),
        ),
        (
            "CoreError: refused [session_access_denied: ]",
            Some(Problem::Denied(
                "no permission to read its saved files".into(),
            )),
        ),
        ("LogicalSessionConflict: session is already open", None),
        ("OutOfMemory", None),
    ] {
        assert_eq!(Problem::of(line), problem, "{line}");
    }
}

#[test]
fn transcript_unreadable_access_denied_refusal_maps_to_permission_denied() {
    let denied_json = serde_json::json!({
        "error": "transcript_unreadable",
        "session_id": SECOND,
        "cause": "AccessDenied",
    })
    .to_string();
    let detail = refusal_detail(
        &denied_json,
        "the saved session cannot be read: permission denied".into(),
    );
    assert_eq!(
        split_denied(&detail),
        (
            "the saved session cannot be read: permission denied",
            Some("")
        )
    );
    let status_line = format!("CoreError: {detail}");
    assert_eq!(
        Problem::of(&status_line),
        Some(Problem::Denied(
            "no permission to read its saved files".into(),
        ))
    );
    assert_eq!(
        during_a_session("older notes", &status_line),
        "Could not open 'older notes': no permission to read its saved files (CoreError: the saved session cannot be read: permission denied). You are still in the session you had open."
    );

    let other_json = serde_json::json!({
        "error": "transcript_unreadable",
        "session_id": SECOND,
        "cause": "InvalidTranscript",
    })
    .to_string();
    let other_detail = refusal_detail(&other_json, "the saved session cannot be read".into());
    assert_eq!(other_detail, "the saved session cannot be read");
    assert_eq!(Problem::of(&format!("CoreError: {other_detail}")), None);
}

#[test]
fn opening_an_unreadable_session_by_id_shows_permission_denied_while_title_says_no_match() {
    let denied_json = serde_json::json!({
        "error": "transcript_unreadable",
        "session_id": SECOND,
        "cause": "AccessDenied",
    })
    .to_string();
    let detail = refusal_detail(
        &denied_json,
        "the saved session cannot be read: permission denied".into(),
    );
    let told = format!("CoreError: {detail}");
    let failed_by_id = FailedStart::Unresolved {
        query: SECOND.into(),
        detail: format!("error: --resume: {}", in_words(&told)),
    };

    let d_id = started_after(failed_by_id.clone(), true);
    let shown_id = flat(&d_id);
    assert!(
        shown_id.contains(&format!(
            "Could not open '{SECOND}': no permission to read its saved files: CoreError: the saved session cannot be read: permission denied."
        )),
        "{shown_id}"
    );
    assert!(!shown_id.contains("no session matching"), "{shown_id}");
    assert!(!shown_id.contains("no saved sessions"), "{shown_id}");
    assert!(!shown_id.contains("session_access_denied"), "{shown_id}");
    assert!(
        failed_by_id
            .refusal()
            .contains("no permission to read its saved files"),
        "{}",
        failed_by_id.refusal()
    );

    let failed_create = FailedStart::NotOpened {
        id: SECOND.into(),
        label: "older notes".into(),
        detail: "core error: AccessDenied".into(),
        status_line: "CoreError: core error: AccessDenied".into(),
    };
    let d_create = started_after(failed_create, true);
    let shown_create = flat(&d_create);
    assert!(
        shown_create.contains(
            "Could not open 'older notes': no permission to read or write its saved files (core error: AccessDenied)."
        ),
        "{shown_create}"
    );

    let d_title = started_after(unresolved("saved question"), true);
    let shown_title = flat(&d_title);
    assert!(
        shown_title.contains(
            "Could not open 'saved question': no session matching 'saved question' (2 sessions in this directory)."
        ),
        "{shown_title}"
    );
}
