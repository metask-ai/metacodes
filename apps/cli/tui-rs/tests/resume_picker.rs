mod common;

use std::path::Path;
use std::time::Duration;
use std::time::SystemTime;
use std::time::UNIX_EPOCH;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::event::SavedBlock;
use metacodes_tui::kernel::event::SavedMessage;
use metacodes_tui::transcript::CellKind;

const TITLE: &str = "Resume a session";
const FIRST: &str = "aaaa00000000000000000001";
const SECOND: &str = "bbbb00000000000000000002";

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn driver(script: &str) -> Driver {
    Driver::new(script, 80, 24, Path::new("/work/project"))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(key(KeyCode::Enter));
}

fn screen(d: &Driver) -> String {
    d.rows().join("\n")
}

fn ns_ago(seconds: u64) -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .saturating_sub(Duration::from_secs(seconds))
        .as_nanos()
}

fn listing(first_title: &str) -> String {
    serde_json::json!({
        "project_dir": "/p",
        "sessions": [
            {"session_id": FIRST, "title": first_title, "model": "m1", "last_modified_ns": ns_ago(5 * 60 + 2), "message_count": 4},
            {"session_id": SECOND, "title": "", "model": "model-two", "last_modified_ns": ns_ago(3 * 3600 + 2), "message_count": 2},
        ]
    })
    .to_string()
}

fn saved(role: &str, text: &str) -> SavedMessage {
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

fn with_two_sessions(script: &str) -> Driver {
    let mut d = driver(script);
    d.kernel.sessions_json = Some(listing("fix the build"));
    for id in [FIRST, SECOND] {
        d.kernel.saved_sessions.insert(
            id.into(),
            vec![
                saved("user", &format!("question in {id}")),
                saved("assistant", "old answer"),
            ],
        );
    }
    d
}

fn resumed(d: &Driver) -> Vec<String> {
    d.kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Resume(id) => Some(id.clone()),
            _ => None,
        })
        .collect()
}

fn row_with<'a>(rows: &'a [String], needle: &str) -> &'a str {
    rows.iter()
        .find(|r| r.contains(needle))
        .unwrap_or_else(|| panic!("no row with {needle:?} in {rows:#?}"))
}

#[test]
fn bare_resume_opens_a_picker_with_title_time_and_model_on_each_row() {
    let mut d = with_two_sessions("");
    send(&mut d, "/resume");
    let rows = d.rows();
    assert!(rows.iter().any(|r| r.contains(TITLE)), "{rows:#?}");
    let first = row_with(&rows, "fix the build");
    assert!(first.contains('❯'), "{first:?}");
    assert!(first.contains("5m ago"), "{first:?}");
    assert!(first.contains("m1"), "{first:?}");
    assert!(!first.contains("1."), "{first:?}");
    assert!(!first.contains(FIRST), "{first:?}");
    let second = row_with(&rows, "(no title)");
    assert!(!second.contains('❯'), "{second:?}");
    assert!(second.contains("3h ago"), "{second:?}");
    assert!(second.contains("model-two"), "{second:?}");
    assert!(!second.contains("2."), "{second:?}");
    assert!(!second.contains(SECOND), "{second:?}");
    assert!(rows.iter().any(|r| r.contains("[All]")), "{rows:#?}");
    let column = |row: &str, needle: &str| row[..row.find(needle).unwrap()].chars().count();
    assert_eq!(
        column(first, "5m ago"),
        column(second, "3h ago"),
        "{rows:#?}"
    );
    assert_eq!(
        column(first, "m1"),
        column(second, "model-two"),
        "{rows:#?}"
    );
    assert!(
        !screen(&d).contains("Recent sessions (most recent first)"),
        "{rows:#?}"
    );
    assert_eq!(
        d.kernel.calls,
        vec![Call::ListSessionsQuery(
            metacodes_tui::kernel::SessionListQuery::default()
        )]
    );
}

#[test]
fn arrows_move_the_selection_and_enter_resumes_the_selected_session() {
    let mut d = with_two_sessions("");
    send(&mut d, "/resume");
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Down));
    let rows = d.rows();
    assert!(row_with(&rows, "(no title)").contains('❯'), "{rows:#?}");
    d.event(key(KeyCode::Up));
    let rows = d.rows();
    assert!(row_with(&rows, "fix the build").contains('❯'), "{rows:#?}");
    d.event(key(KeyCode::Down));
    assert!(resumed(&d).is_empty());
    d.event(key(KeyCode::Enter));

    assert_eq!(resumed(&d), vec![SECOND.to_string()]);
    assert!(!screen(&d).contains(TITLE), "{}", screen(&d));
    let cells: Vec<(CellKind, String)> = d
        .state
        .transcript
        .cells()
        .iter()
        .map(|c| (c.kind, c.text.clone()))
        .collect();
    assert_eq!(cells[0].0, CellKind::Banner);
    assert_eq!(cells[1].1, format!("question in {SECOND}"));
    assert_eq!(cells[2].1, "old answer");
    assert_eq!(cells[3], (CellKind::User, "/resume (no title)".to_string()));
    assert!(!cells[3].1.contains(SECOND));
    assert_eq!(
        cells.last().unwrap(),
        &(
            CellKind::CommandResult,
            "Resumed session (2 messages). Continue by sending a message.".to_string()
        )
    );
}

#[test]
fn esc_closes_the_picker_without_resuming() {
    let mut d = with_two_sessions("");
    send(&mut d, "/resume");
    assert!(screen(&d).contains(TITLE));
    d.event(key(KeyCode::Esc));
    assert!(!screen(&d).contains(TITLE), "{}", screen(&d));
    assert!(resumed(&d).is_empty());
    let last = d.state.transcript.cells().last().unwrap();
    assert_eq!(
        (last.kind, last.text.as_str()),
        (CellKind::ResultDim, "Resume picker dismissed")
    );
    send(&mut d, "/resume");
    assert!(screen(&d).contains(TITLE));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('c'),
        KeyModifiers::CONTROL,
    )));
    assert!(!screen(&d).contains(TITLE), "{}", screen(&d));
    assert!(resumed(&d).is_empty());
}

#[test]
fn terminal_title_shares_the_picker_title_and_refreshes_only_when_needed() {
    use metacodes_tui::app::Effect;
    use metacodes_tui::app::calls;
    use metacodes_tui::app::sessions;
    use metacodes_tui::term::title;

    let entry = sessions::SessionEntry {
        session_id: FIRST.into(),
        title: "  美国现代海军装备更新计划\n\x1b]0;pwn\x07\u{202E}第二行  ".into(),
        model: "m1".into(),
        message_count: 4,
        last_modified_ns: 0,
        ..Default::default()
    };
    let picker_title = sessions::title(&entry);
    let tab_title = sessions::session_title(&entry).unwrap();
    assert_eq!(picker_title, tab_title);
    assert_eq!(tab_title, "美国现代海军装备更新计划 第二行");
    assert_eq!(
        title::compose_for_sanitized("~", Some(&tab_title), title::Phase::ActionRequired),
        "● 美国现代海军装备更新计划 第二行 · metacodes"
    );

    let empty = sessions::SessionEntry {
        title: "   \x1b]0;only\x07   ".into(),
        ..entry.clone()
    };
    assert_eq!(sessions::session_title(&empty), None);
    assert_eq!(sessions::title(&empty), sessions::NO_TITLE);

    let list_calls = |d: &Driver| {
        d.kernel
            .calls
            .iter()
            .filter(|c| matches!(c, Call::ListSessions))
            .count()
    };

    let mut d =
        with_two_sessions("await-input\nassistant ok\nend\nawait-input\nassistant ok2\nend\n");
    assert_eq!(d.state.session_title, None);
    send(&mut d, "/resume");
    d.event(key(KeyCode::Enter));
    assert_eq!(d.state.session_title.as_deref(), Some("fix the build"));
    let after_resume = list_calls(&d);

    let finished = calls::finish_run(&mut d.kernel).unwrap();
    d.event(finished);
    assert_eq!(list_calls(&d), after_resume);

    send(&mut d, "turn with cached title");
    d.advance(3);
    assert!(!d.state.is_generating());
    assert_eq!(list_calls(&d), after_resume);
    assert_eq!(d.state.session_title.as_deref(), Some("fix the build"));

    d.kernel.resume_id = Some(FIRST.into());
    d.kernel.sessions_json = Some(listing("renamed title"));
    let refresh = calls::perform(
        &mut d.kernel,
        calls::Ask::SessionTitle {
            epoch: d.state.session_epoch,
            id: None,
        },
    );
    d.event(refresh);
    assert_eq!(d.state.session_title.as_deref(), Some("renamed title"));
    let after_rename = list_calls(&d);

    send(&mut d, "/clear");
    assert_eq!(d.state.session_title, None);
    assert_eq!(list_calls(&d), after_rename);

    d.kernel.sessions_json = Some(listing("first prompt title"));
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        Event::Kernel(metacodes_tui::kernel::KernelMsg::RunEnded(
            metacodes_tui::kernel::RunEnd {
                outcome: metacodes_tui::kernel::RunOutcome::Completed,
                error: None,
                stop: None,
                turns: 1,
                tool_calls: 0,
            },
        )),
        std::time::Instant::now(),
    );
    assert!(
        fx.iter()
            .any(|e| matches!(e, Effect::Kernel(calls::Ask::SessionTitle { id: None, .. })))
    );
    for effect in fx {
        if let Effect::Kernel(ask) = effect {
            let ev = calls::perform(&mut d.kernel, ask);
            d.event(ev);
        }
    }
    assert_eq!(d.state.session_title.as_deref(), Some("first prompt title"));
    assert_eq!(list_calls(&d), after_rename + 1);
}

#[test]
fn an_empty_list_says_there_is_nothing_to_resume_and_enter_does_nothing() {
    let mut d = driver("");
    d.kernel.sessions_json = Some(r#"{"project_dir":"/p","sessions":[]}"#.into());
    send(&mut d, "/resume");
    let rows = d.rows();
    assert!(rows.iter().any(|r| r.contains(TITLE)), "{rows:#?}");
    row_with(&rows, "No previous sessions in this project.");
    d.event(key(KeyCode::Enter));
    d.event(key(KeyCode::Down));
    assert!(resumed(&d).is_empty());
    d.event(key(KeyCode::Esc));
    assert!(!screen(&d).contains(TITLE), "{}", screen(&d));
}

#[test]
fn control_characters_in_a_title_are_replaced_before_they_reach_the_screen() {
    let mut d = driver("");
    d.kernel.sessions_json = Some(listing("fix\u{1b}[2J the\u{7} build\nnow"));
    send(&mut d, "/resume");
    let rows = d.rows();
    let row = row_with(&rows, "build");
    assert!(row.contains("fix the build now"), "{row:?}");
    assert!(!row.contains("[2J"), "{row:?}");
    assert!(!row.contains('\u{FFFD}'), "{row:?}");
    let shown = metacodes_tui::view::overlay_lines(&d.state, 80).expect("picker");
    for line in shown {
        for span in line.spans {
            assert!(
                !span.content.chars().any(char::is_control),
                "{:?}",
                span.content
            );
        }
    }
}

#[test]
fn a_long_list_scrolls_to_keep_the_selection_on_screen() {
    let mut d = driver("");
    let sessions: Vec<serde_json::Value> = (0..40)
        .map(|i| {
            serde_json::json!({
                "session_id": format!("cccc{i:020}"),
                "title": format!("session number {i:02}"),
                "model": "m",
                "last_modified_ns": ns_ago(60 * (i + 1)),
                "message_count": 2,
            })
        })
        .collect();
    d.kernel.sessions_json =
        Some(serde_json::json!({"project_dir": "/p", "sessions": sessions}).to_string());
    send(&mut d, "/resume");
    for _ in 0..30 {
        d.event(key(KeyCode::Down));
    }
    let rows = d.rows();
    assert!(
        row_with(&rows, "session number 30").contains('❯'),
        "{rows:#?}"
    );
    assert!(!rows.iter().any(|r| r.contains("session number 00")));
    d.event(key(KeyCode::Enter));
    assert_eq!(resumed(&d), vec![format!("cccc{:020}", 30)]);
}

#[test]
fn enter_during_a_reply_holds_the_resume_until_the_reply_ends() {
    let mut d = with_two_sessions("assistant working\nend\n");
    send(&mut d, "go");
    assert!(d.state.is_generating());
    send(&mut d, "/resume");
    assert!(screen(&d).contains(TITLE), "{}", screen(&d));
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    assert!(!screen(&d).contains(TITLE), "{}", screen(&d));
    assert!(resumed(&d).is_empty());
    assert!(
        d.state
            .queued
            .iter()
            .any(|q| q.text == "/resume (no title)"),
        "{:#?}",
        d.state.queued
    );
    assert!(
        !d.state.queued.iter().any(|q| q.text.contains(SECOND)),
        "{:#?}",
        d.state.queued
    );
    d.advance(4);
    assert!(!d.state.is_generating());
    assert_eq!(resumed(&d), vec![SECOND.to_string()]);
}

#[test]
fn resume_with_an_argument_opens_the_picker_prefilled_and_waits_for_enter() {
    let mut d = with_two_sessions("");
    send(&mut d, "/resume fix");
    assert!(resumed(&d).is_empty());
    assert!(screen(&d).contains(TITLE), "{}", screen(&d));
    assert_eq!(
        d.state.resume_picker.as_ref().map(|p| p.query.as_str()),
        Some("fix")
    );
    d.event(key(KeyCode::Enter));
    assert_eq!(resumed(&d), vec![FIRST.to_string()]);
    assert!(!screen(&d).contains(TITLE), "{}", screen(&d));
}

#[test]
fn a_paste_while_the_picker_is_open_does_not_reach_the_prompt() {
    let mut d = with_two_sessions("");
    send(&mut d, "/resume");
    d.event(Event::Paste("hello".into()));
    assert_eq!(
        d.state.resume_picker.as_ref().map(|p| p.query.as_str()),
        Some("hello")
    );
    assert_eq!(d.state.composer.text(), "");
    d.event(key(KeyCode::Esc));
    assert!(d.state.resume_picker.is_some());
    assert_eq!(
        d.state.resume_picker.as_ref().map(|p| p.query.as_str()),
        Some("")
    );
    d.event(key(KeyCode::Esc));
    assert!(d.state.resume_picker.is_none());
    assert_eq!(d.state.composer.text(), "");
    assert!(resumed(&d).is_empty());
}

#[test]
fn picker_defaults_to_all_sources_and_delegates_tab_sort_and_search_to_engine() {
    let mut d = driver("");
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {
                    "session_id": FIRST,
                    "display_label": "fix the build",
                    "title": "fix the build",
                    "creator_product": "metacodes",
                    "model": "m1",
                    "created_at_ms": 1000,
                    "last_modified_ns": ns_ago(60),
                    "message_count": 4,
                    "byte_size": 4096
                },
                {
                    "session_id": SECOND,
                    "display_label": "desktop review",
                    "title": "desktop review",
                    "creator_product": "metawork",
                    "model": "m2",
                    "created_at_ms": 2000,
                    "last_modified_ns": ns_ago(120),
                    "message_count": 6,
                    "byte_size": 8192
                }
            ]
        })
        .to_string(),
    );
    send(&mut d, "/resume");
    let rows = d.rows();
    assert!(rows.iter().any(|r| r.contains("[All]")), "{rows:#?}");
    assert!(
        rows.iter().any(|r| r.contains("fix the build")),
        "{rows:#?}"
    );
    assert!(
        rows.iter().any(|r| r.contains("desktop review")),
        "{rows:#?}"
    );
    assert!(rows.iter().any(|r| r.contains("metacodes")), "{rows:#?}");
    assert!(rows.iter().any(|r| r.contains("metawork")), "{rows:#?}");
    assert!(!screen(&d).contains(FIRST));
    assert!(!screen(&d).contains(SECOND));

    d.event(key(KeyCode::Tab));
    let rows = d.rows();
    assert!(rows.iter().any(|r| r.contains("[metacodes]")), "{rows:#?}");
    assert!(
        rows.iter().any(|r| r.contains("fix the build")),
        "{rows:#?}"
    );
    assert!(
        !rows.iter().any(|r| r.contains("desktop review")),
        "{rows:#?}"
    );

    d.event(key(KeyCode::Tab));
    let rows = d.rows();
    assert!(rows.iter().any(|r| r.contains("[metawork]")), "{rows:#?}");
    assert!(
        !rows.iter().any(|r| r.contains("fix the build")),
        "{rows:#?}"
    );
    assert!(
        rows.iter().any(|r| r.contains("desktop review")),
        "{rows:#?}"
    );

    d.event(key(KeyCode::Tab));
    assert!(d.rows().iter().any(|r| r.contains("[All]")));

    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('s'),
        KeyModifiers::CONTROL,
    )));
    assert!(
        d.kernel.calls.iter().any(|c| matches!(
            c,
            Call::ListSessionsQuery(q) if q.sort == "created_desc"
        )),
        "{:#?}",
        d.kernel.calls
    );
    let rows = d.rows();
    assert!(
        rows.iter().any(|r| r.contains("sort: created")),
        "{rows:#?}"
    );
    assert!(row_with(&rows, "desktop review").contains('❯'), "{rows:#?}");
}

#[test]
fn ctrl_r_renames_active_and_inactive_sessions_and_shows_busy_and_validation_hints() {
    let mut d = with_two_sessions("");
    d.kernel.resume_id = Some(FIRST.into());
    d.state.auto_title_pending = true;
    send(&mut d, "/resume");

    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    assert!(
        d.state
            .resume_picker
            .as_ref()
            .and_then(|p| p.renaming.as_ref())
            .is_some()
    );
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('u'),
        KeyModifiers::CONTROL,
    )));
    d.event(Event::Paste("a".repeat(260)));
    assert!(
        screen(&d).contains("256 bytes"),
        "expected instant length hint:\n{}",
        screen(&d)
    );
    d.event(key(KeyCode::Enter));
    assert!(
        !d.kernel
            .calls
            .iter()
            .any(|c| matches!(c, Call::RenameSession { .. }))
    );

    d.event(key(KeyCode::Esc));
    assert!(d.state.resume_picker.is_some());
    assert!(
        d.state
            .resume_picker
            .as_ref()
            .and_then(|p| p.renaming.as_ref())
            .is_none()
    );

    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('u'),
        KeyModifiers::CONTROL,
    )));
    d.event(Event::Paste("排查超时".into()));
    d.kernel.rename_error = Some("Busy: Session has an active run".into());
    d.event(key(KeyCode::Enter));
    assert!(
        screen(&d).contains("Cannot rename active session while a run or compact is in progress."),
        "{}",
        screen(&d)
    );

    d.kernel.rename_error = None;
    d.event(key(KeyCode::Enter));
    assert!(
        d.kernel.calls.iter().any(|c| matches!(
            c,
            Call::RenameSession {
                session_id,
                custom_title
            } if session_id == FIRST && custom_title == "排查超时"
        )),
        "{:#?}",
        d.kernel.calls
    );
    assert_eq!(d.state.session_title.as_deref(), Some("排查超时"));
    assert!(!d.state.auto_title_pending);
    assert!(screen(&d).contains("排查超时"), "{}", screen(&d));
}

#[test]
fn idle_poll_events_refreshes_session_title_and_stops_when_settled_or_expired() {
    use metacodes_tui::kernel::CoreEvent;
    use metacodes_tui::kernel::event::SessionTitleUpdated;
    use metacodes_tui::term::title;

    let mut d = driver("await-input\nassistant done\nend\n");
    assert!(!d.state.auto_title_pending);
    d.event(Event::Tick);
    assert_eq!(d.kernel.poll_events_calls, 0);

    send(&mut d, "fix timeout");
    d.advance(3);
    assert!(!d.state.is_generating());
    assert!(d.state.auto_title_pending);

    d.kernel
        .pending_poll_events
        .push_back(CoreEvent::SessionTitleUpdated(SessionTitleUpdated {
            session_id: FIRST.into(),
            title: "\u{1b}]0;evil\u{7}排查 Windows 超时".into(),
            display_label: "排查 Windows 超时".into(),
            title_source: "auto".into(),
        }));
    d.event(Event::Tick);
    assert_eq!(d.kernel.poll_events_calls, 1);
    assert_eq!(d.state.session_title.as_deref(), Some("排查 Windows 超时"));
    assert!(!d.state.auto_title_pending);
    assert_eq!(
        title::osc_sequence(&title::compose_for_sanitized(
            "project",
            d.state.session_title.as_deref(),
            title::Phase::Idle,
        ))
        .as_deref(),
        Some("\x1b]0;排查 Windows 超时 · metacodes\x07")
    );

    d.event(Event::Tick);
    assert_eq!(d.kernel.poll_events_calls, 1);
}

#[test]
fn a_long_model_name_is_clipped_so_the_title_and_age_stay_on_the_row() {
    let mut d = driver("");
    let model = "provider/".repeat(12);
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [{"session_id": FIRST, "title": "fix the build", "model": model, "last_modified_ns": ns_ago(5 * 60 + 2), "message_count": 4}]
        })
        .to_string(),
    );
    send(&mut d, "/resume");
    let rows = d.rows();
    let row = row_with(&rows, "fix the build");
    assert!(row.contains("5m ago"), "{row:?}");
    assert!(row.contains("provider/provider/"), "{row:?}");
    assert!(row.contains('…'), "{row:?}");
}
