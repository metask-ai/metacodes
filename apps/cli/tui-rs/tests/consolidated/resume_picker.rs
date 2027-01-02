use std::path::Path;
use std::time::Duration;
use std::time::SystemTime;
use std::time::UNIX_EPOCH;

use crate::common::Driver;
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
            {"session_id": FIRST, "title": first_title, "auto_title": first_title, "model": "m1", "last_modified_ns": ns_ago(5 * 60 + 2), "message_count": 4},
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
    let second = row_with(&rows, "(untitled session)");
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
    assert!(
        row_with(&rows, "(untitled session)").contains('❯'),
        "{rows:#?}"
    );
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
    assert_eq!(
        cells[3],
        (CellKind::User, "/resume (untitled session)".to_string())
    );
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
fn the_wheel_over_the_picker_moves_the_selection_and_leaves_the_transcript_alone() {
    use crossterm::event::MouseEvent;
    use crossterm::event::MouseEventKind;
    let mouse = |kind, row| {
        Event::Mouse(MouseEvent {
            kind,
            column: 5,
            row,
            modifiers: KeyModifiers::NONE,
        })
    };
    let mut d = driver("");
    d.state.mouse = true;
    for i in 0..120 {
        d.state
            .transcript
            .push(CellKind::CommandResult, &format!("line {i}"));
    }
    d.state.transcript.scroll_to_bottom();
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
    let sel = |d: &Driver| d.state.resume_picker.as_ref().expect("picker").sel;
    let areas = metacodes_tui::view::layout(&d.state);
    let row = areas.dialog.y + 1;
    for _ in 0..3 {
        d.event(mouse(MouseEventKind::ScrollDown, row));
    }
    assert_eq!(sel(&d), 3);
    d.event(mouse(MouseEventKind::ScrollUp, row));
    assert_eq!(sel(&d), 2);
    assert!(d.state.transcript.is_following());
    d.event(key(KeyCode::Enter));
    assert_eq!(resumed(&d), vec![format!("cccc{:020}", 2)]);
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
            .any(|q| q.text == "/resume (untitled session)"),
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

    let second_row = d
        .state
        .resume_picker
        .as_ref()
        .and_then(|p| p.sessions.iter().position(|e| e.session_id == SECOND))
        .expect("second session listed");
    for _ in 0..second_row {
        d.event(key(KeyCode::Down));
    }
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    d.event(Event::Paste("旧会话".into()));
    d.event(key(KeyCode::Enter));
    assert!(
        d.kernel.calls.iter().any(|c| matches!(
            c,
            Call::RenameSession {
                session_id,
                custom_title
            } if session_id == SECOND && custom_title == "旧会话"
        )),
        "{:#?}",
        d.kernel.calls
    );
    assert_eq!(d.state.session_title.as_deref(), Some("排查超时"));
    assert!(screen(&d).contains("旧会话"), "{}", screen(&d));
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

fn ctrl(c: char) -> Event {
    Event::Key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::CONTROL))
}

fn title_update(session_id: &str, title: &str) -> metacodes_tui::kernel::CoreEvent {
    metacodes_tui::kernel::CoreEvent::SessionTitleUpdated(
        metacodes_tui::kernel::event::SessionTitleUpdated {
            session_id: session_id.into(),
            title: title.into(),
            display_label: title.into(),
            title_source: "auto".into(),
        },
    )
}

fn finish_first_turn(d: &mut Driver, prompt: &str) {
    send(d, prompt);
    d.advance(3);
    assert!(!d.state.is_generating());
}

fn polls_on_tick(d: &mut Driver) -> usize {
    let before = d.kernel.poll_events_calls;
    d.event(Event::Tick);
    d.kernel.poll_events_calls - before
}

fn session_calls(d: &Driver) -> Vec<Call> {
    d.kernel
        .calls
        .iter()
        .filter(|c| {
            matches!(
                c,
                Call::ListSessions
                    | Call::ListSessionsQuery(_)
                    | Call::ResolveSession { .. }
                    | Call::Resume(_)
            )
        })
        .cloned()
        .collect()
}

fn startup_options() -> metacodes_tui::app::run::RunOptions {
    metacodes_tui::app::run::RunOptions {
        auto_interval: None,
        probe_kitty: false,
        debug_keys: true,
        verbose: false,
        state_dir: None,
        sessions_dir: None,
        state_root: None,
        preview: 0,
        no_theme: true,
        cli_permissions: metacodes_tui::app::settings::CliPermissions::default(),
        add_dirs: Vec::new(),
        newline: None,
        first_choice_allowed: false,
        recovered: None,
    }
}

fn start_up(d: &mut Driver) {
    let mut state = metacodes_tui::app::run::prepare_state(
        &mut d.kernel,
        &startup_options(),
        80,
        24,
        &mut metacodes_tui::app::startup::SuggestionGit::off(),
    );
    state.debug_keys = true;
    state.answer_timing = metacodes_tui::app::gate::Timing::IMMEDIATE;
    d.state = state;
}

#[test]
fn clear_lets_the_next_first_turn_poll_for_an_auto_title_again() {
    let mut d = driver("await-input\nassistant one\nend\nawait-input\nassistant two\nend\n");
    finish_first_turn(&mut d, "first");
    assert!(d.state.auto_title_pending);
    d.kernel
        .pending_poll_events
        .push_back(title_update(FIRST, "first title"));
    assert_eq!(polls_on_tick(&mut d), 1);
    assert_eq!(d.state.session_title.as_deref(), Some("first title"));
    assert!(!d.state.auto_title_pending);

    send(&mut d, "/clear");
    assert_eq!(d.state.session_title, None);
    assert!(!d.state.auto_title_pending);
    assert_eq!(polls_on_tick(&mut d), 0);

    finish_first_turn(&mut d, "second");
    assert!(d.state.auto_title_pending);
    d.kernel
        .pending_poll_events
        .push_back(title_update(FIRST, "second title"));
    assert_eq!(polls_on_tick(&mut d), 1);
    assert_eq!(d.state.session_title.as_deref(), Some("second title"));
}

#[test]
fn picker_rows_tell_same_titled_sessions_apart_by_display_label() {
    let mut d = driver("");
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {"session_id": FIRST, "title": "fix the build", "display_label": "fix the build · 12-20 09:30\u{1b}]0;pwn\u{7}", "model": "m1", "last_modified_ns": ns_ago(60), "message_count": 4},
                {"session_id": SECOND, "title": "fix the build", "display_label": "fix the build · 12-19 16:56", "model": "m1", "last_modified_ns": ns_ago(3600 + 2), "message_count": 2},
            ]
        })
        .to_string(),
    );
    send(&mut d, "/resume");
    let rows = d.rows();
    let first = row_with(&rows, "fix the build · 12-20 09:30");
    assert!(first.contains('❯'), "{first:?}");
    assert!(!first.contains("pwn"), "{first:?}");
    assert!(!first.contains("]0;"), "{first:?}");
    let second = row_with(&rows, "fix the build · 12-19 16:56");
    assert!(!second.contains('❯'), "{second:?}");
    assert!(!screen(&d).contains(FIRST));
    assert!(!screen(&d).contains(SECOND));

    let listing =
        metacodes_tui::app::sessions::parse(d.kernel.sessions_json.as_deref().unwrap()).unwrap();
    let report = metacodes_tui::app::sessions::report(&metacodes_tui::app::sessions::Picker::new(
        listing,
        metacodes_tui::app::sessions::now_ns(),
    ));
    assert!(
        report.contains("  fix the build · 12-20 09:30  ("),
        "{report}"
    );
    assert!(
        report.contains("  fix the build · 12-19 16:56  ("),
        "{report}"
    );
    assert!(!report.contains("pwn"), "{report}");
}

#[test]
fn resuming_a_session_drops_a_pending_auto_title_poll() {
    let mut d =
        with_two_sessions("await-input\nassistant one\nend\nawait-input\nassistant two\nend\n");
    finish_first_turn(&mut d, "first");
    assert!(d.state.auto_title_pending);

    send(&mut d, "/resume");
    d.event(key(KeyCode::Enter));
    assert_eq!(resumed(&d), vec![FIRST.to_string()]);
    assert_eq!(d.state.session_title.as_deref(), Some("fix the build"));
    assert!(!d.state.auto_title_pending);
    assert_eq!(polls_on_tick(&mut d), 0);

    finish_first_turn(&mut d, "after resume");
    assert!(!d.state.auto_title_pending);
    assert_eq!(polls_on_tick(&mut d), 0);
}

#[test]
fn a_titled_session_resumed_with_slash_resume_never_polls_for_an_auto_title() {
    let mut d = with_two_sessions("await-input\nassistant one\nend\n");
    send(&mut d, "/resume");
    d.event(key(KeyCode::Enter));
    assert_eq!(resumed(&d), vec![FIRST.to_string()]);

    finish_first_turn(&mut d, "after resume");
    assert!(!d.state.auto_title_pending);
    assert_eq!(polls_on_tick(&mut d), 0);
}

#[test]
fn an_untitled_session_resumed_with_slash_resume_arms_the_poll_once_after_the_next_turn() {
    let mut d =
        with_two_sessions("await-input\nassistant one\nend\nawait-input\nassistant two\nend\n");
    send(&mut d, "/resume");
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    assert_eq!(resumed(&d), vec![SECOND.to_string()]);
    assert!(!d.state.auto_title_pending);
    assert_eq!(polls_on_tick(&mut d), 0);

    finish_first_turn(&mut d, "after resume");
    assert!(d.state.auto_title_pending);
    let armed = d.state.clock;
    assert_eq!(polls_on_tick(&mut d), 1);
    d.state.clock = armed + metacodes_tui::app::AUTO_TITLE_POLL_WINDOW + Duration::from_millis(1);
    assert_eq!(polls_on_tick(&mut d), 0);
    assert!(!d.state.auto_title_pending);

    finish_first_turn(&mut d, "second turn after resume");
    assert!(!d.state.auto_title_pending);
    assert_eq!(polls_on_tick(&mut d), 0);
}

#[test]
fn a_bare_resume_at_startup_opens_the_picker_on_the_latest_session_without_numbers_or_ids() {
    let mut d = with_two_sessions("");
    d.kernel.open_resume_picker = true;
    start_up(&mut d);
    let picker = d
        .state
        .resume_picker
        .as_ref()
        .expect("picker open at startup");
    assert_eq!(picker.sel, 0);
    assert_eq!(picker.query, "");
    let rows = d.rows();
    assert!(rows.iter().any(|r| r.contains(TITLE)), "{rows:#?}");
    let first = row_with(&rows, "fix the build");
    assert!(first.contains('❯'), "{first:?}");
    assert!(!first.contains("1."), "{first:?}");
    let second = row_with(&rows, "(untitled session)");
    assert!(!second.contains('❯'), "{second:?}");
    assert!(!second.contains("2."), "{second:?}");
    assert!(!screen(&d).contains(FIRST), "{rows:#?}");
    assert!(!screen(&d).contains(SECOND), "{rows:#?}");
    assert_eq!(
        session_calls(&d),
        vec![Call::ListSessionsQuery(
            metacodes_tui::kernel::SessionListQuery::default()
        )]
    );

    d.event(key(KeyCode::Enter));
    assert_eq!(resumed(&d), vec![FIRST.to_string()]);
    assert!(d.state.resume_picker.is_none());
    assert_eq!(d.state.session_title.as_deref(), Some("fix the build"));
    let rows = d.rows();
    let echo = row_with(&rows, "❯ /resume");
    assert_eq!(echo.trim(), "❯ /resume fix the build", "{rows:#?}");
}

#[test]
fn a_bare_resume_at_startup_in_an_empty_directory_shows_the_empty_picker() {
    let mut d = driver("");
    d.kernel.sessions_json = Some(r#"{"project_dir":"/p","sessions":[]}"#.into());
    d.kernel.open_resume_picker = true;
    start_up(&mut d);
    assert!(d.state.resume_picker.is_some());
    let rows = d.rows();
    assert!(rows.iter().any(|r| r.contains(TITLE)), "{rows:#?}");
    assert!(
        rows.iter()
            .any(|r| r.contains(metacodes_tui::app::sessions::EMPTY)),
        "{rows:#?}"
    );
    d.event(key(KeyCode::Enter));
    assert!(resumed(&d).is_empty());
    assert!(d.state.resume_picker.is_some());
}

#[test]
fn without_a_bare_resume_the_startup_opens_no_picker() {
    let mut d = with_two_sessions("");
    start_up(&mut d);
    assert!(d.state.resume_picker.is_none());
    assert!(session_calls(&d).is_empty(), "{:#?}", d.kernel.calls);
}

#[test]
fn a_titled_session_resumed_at_startup_never_polls_for_an_auto_title() {
    let mut d = with_two_sessions("await-input\nassistant one\nend\n");
    d.kernel.resume_id = Some(FIRST.into());
    d.kernel.saved_messages = vec![
        saved("user", "old question"),
        saved("assistant", "old answer"),
    ];
    start_up(&mut d);
    assert_eq!(d.state.session_title.as_deref(), Some("fix the build"));
    finish_first_turn(&mut d, "after startup resume");
    assert!(!d.state.auto_title_pending);
    assert_eq!(polls_on_tick(&mut d), 0);
}

#[test]
fn an_untitled_session_resumed_at_startup_arms_the_poll_once_after_the_next_turn() {
    let mut d =
        with_two_sessions("await-input\nassistant one\nend\nawait-input\nassistant two\nend\n");
    d.kernel.resume_id = Some(SECOND.into());
    d.kernel.saved_messages = vec![
        saved("user", "old question"),
        saved("assistant", "old answer"),
    ];
    start_up(&mut d);
    assert_eq!(d.state.session_title, None);
    assert!(!d.state.auto_title_pending);
    finish_first_turn(&mut d, "after startup resume");
    assert!(d.state.auto_title_pending);
    d.kernel
        .pending_poll_events
        .push_back(title_update(SECOND, "older notes"));
    assert_eq!(polls_on_tick(&mut d), 1);
    assert_eq!(d.state.session_title.as_deref(), Some("older notes"));

    finish_first_turn(&mut d, "second turn after resume");
    assert!(!d.state.auto_title_pending);
    assert_eq!(polls_on_tick(&mut d), 0);
}

#[test]
fn a_session_resumed_at_startup_whose_listing_is_unknown_never_polls_for_an_auto_title() {
    let mut d = driver("await-input\nassistant one\nend\n");
    d.kernel.resume_id = Some(SECOND.into());
    d.kernel.saved_messages = vec![
        saved("user", "old question"),
        saved("assistant", "old answer"),
    ];
    start_up(&mut d);
    finish_first_turn(&mut d, "after startup resume");
    assert!(!d.state.auto_title_pending);
    assert_eq!(polls_on_tick(&mut d), 0);
}

#[test]
fn an_interrupted_first_turn_still_lets_the_next_normal_turn_arm_the_poll() {
    let mut d = driver("await-input\nassistant one\nend\nawait-input\nassistant two\nend\n");
    d.kernel.resume_id = Some(FIRST.into());
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [{"session_id": FIRST, "title": "first", "model": "m1", "last_modified_ns": ns_ago(5), "message_count": 2}]
        })
        .to_string(),
    );
    send(&mut d, "first");
    d.event(key(KeyCode::Esc));
    d.advance(3);
    assert!(!d.state.is_generating());
    assert!(!d.state.auto_title_pending);
    assert_eq!(d.state.session_title.as_deref(), Some("first"));

    finish_first_turn(&mut d, "second");
    assert!(d.state.auto_title_pending);
    assert_eq!(polls_on_tick(&mut d), 1);
}

#[test]
fn first_turn_arms_the_poll_before_the_title_guess_and_the_auto_title_replaces_the_guess() {
    use metacodes_tui::term::title;
    let mut d = driver("await-input\nassistant done\nend\n");
    d.kernel.resume_id = Some(FIRST.into());
    d.kernel.sessions_json = Some(listing("fix timeout please"));
    finish_first_turn(&mut d, "fix timeout please");
    assert_eq!(d.state.session_title.as_deref(), Some("fix timeout please"));
    assert!(d.state.auto_title_pending);
    assert_eq!(
        title::compose_for_sanitized(
            "project",
            d.state.session_title.as_deref(),
            title::Phase::Idle
        ),
        "fix timeout please · metacodes"
    );

    d.kernel
        .pending_poll_events
        .push_back(title_update(FIRST, "排查超时"));
    assert_eq!(polls_on_tick(&mut d), 1);
    assert_eq!(d.state.session_title.as_deref(), Some("排查超时"));
    assert!(!d.state.auto_title_pending);
    assert_eq!(
        title::compose_for_sanitized(
            "project",
            d.state.session_title.as_deref(),
            title::Phase::Idle
        ),
        "排查超时 · metacodes"
    );
    assert_eq!(polls_on_tick(&mut d), 0);
}

#[test]
fn the_auto_title_poll_runs_every_300ms_and_stops_after_seven_seconds_of_injected_time() {
    use metacodes_tui::app::AUTO_TITLE_POLL_INTERVAL;
    use metacodes_tui::app::AUTO_TITLE_POLL_WINDOW;
    let mut d = driver("await-input\nassistant done\nend\n");
    finish_first_turn(&mut d, "fix timeout");
    assert!(d.state.auto_title_pending);
    let armed = d.state.clock;
    assert_eq!(polls_on_tick(&mut d), 1);
    d.state.clock = armed + AUTO_TITLE_POLL_INTERVAL / 2;
    assert_eq!(polls_on_tick(&mut d), 0);
    d.state.clock = armed + AUTO_TITLE_POLL_INTERVAL;
    assert_eq!(polls_on_tick(&mut d), 1);
    d.state.clock = armed + AUTO_TITLE_POLL_WINDOW;
    assert_eq!(polls_on_tick(&mut d), 1);
    assert!(d.state.auto_title_pending);
    d.state.clock = armed + AUTO_TITLE_POLL_WINDOW + Duration::from_millis(1);
    assert_eq!(polls_on_tick(&mut d), 0);
    assert!(!d.state.auto_title_pending);
    d.state.clock = armed + AUTO_TITLE_POLL_WINDOW + Duration::from_secs(5);
    assert_eq!(polls_on_tick(&mut d), 0);
    assert_eq!(d.state.session_title, None);
}

#[test]
fn a_title_update_for_another_session_is_ignored() {
    let mut d = driver("await-input\nassistant done\nend\n");
    d.kernel.resume_id = Some(FIRST.into());
    finish_first_turn(&mut d, "fix timeout");
    assert!(d.state.auto_title_pending);
    d.kernel
        .pending_poll_events
        .push_back(title_update(SECOND, "other session"));
    assert_eq!(polls_on_tick(&mut d), 1);
    assert_eq!(d.state.session_title, None);
    assert!(d.state.auto_title_pending);

    d.state.clock += metacodes_tui::app::AUTO_TITLE_POLL_INTERVAL;
    d.kernel
        .pending_poll_events
        .push_back(title_update(FIRST, "this session"));
    assert_eq!(polls_on_tick(&mut d), 1);
    assert_eq!(d.state.session_title.as_deref(), Some("this session"));
    assert!(!d.state.auto_title_pending);
}

#[test]
fn renaming_the_active_session_during_a_reply_shows_the_busy_hint() {
    let mut d = with_two_sessions("assistant working\nend\n");
    d.kernel.resume_id = Some(FIRST.into());
    send(&mut d, "go");
    assert!(d.state.is_generating());
    send(&mut d, "/resume");
    d.event(ctrl('r'));
    d.event(ctrl('u'));
    d.event(Event::Paste("排查超时".into()));
    d.event(key(KeyCode::Enter));
    assert!(
        d.kernel.calls.iter().any(|c| matches!(
            c,
            Call::RenameSession { session_id, .. } if session_id == FIRST
        )),
        "{:#?}",
        d.kernel.calls
    );
    assert!(
        screen(&d).contains("Cannot rename active session while a run or compact is in progress."),
        "{}",
        screen(&d)
    );
    assert_eq!(d.state.session_title, None);
    assert!(d.state.resume_picker.is_some());
}

#[test]
fn rename_conflicts_and_newer_formats_get_their_own_hints_and_read_only_rows() {
    let mut d = driver("");
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {"session_id": FIRST, "title": "fix the build", "model": "m1", "last_modified_ns": ns_ago(60), "message_count": 4, "format_version": 1},
                {"session_id": SECOND, "title": "future notes", "model": "m2", "last_modified_ns": ns_ago(120), "message_count": 2, "format_version": 2},
            ]
        })
        .to_string(),
    );
    send(&mut d, "/resume");
    let rows = d.rows();
    assert!(
        row_with(&rows, "future notes").contains("[v2 read-only]"),
        "{rows:#?}"
    );
    assert!(
        !row_with(&rows, "fix the build").contains("read-only"),
        "{rows:#?}"
    );

    d.event(ctrl('r'));
    d.event(ctrl('u'));
    d.event(Event::Paste("renamed".into()));
    d.kernel.rename_error = Some("LogicalSessionConflict: held by another process".into());
    d.event(key(KeyCode::Enter));
    assert!(
        screen(&d).contains("Cannot rename: session is open in another process."),
        "{}",
        screen(&d)
    );
    d.kernel.rename_error =
        Some("InvalidArgument: no saved session with this id in this directory".into());
    d.event(key(KeyCode::Enter));
    assert!(
        screen(&d).contains("Cannot rename: session not found, or it cannot be read; check"),
        "{}",
        screen(&d)
    );
    d.kernel.rename_error = Some("UnsupportedTranscriptFormat: v2".into());
    d.event(key(KeyCode::Enter));
    assert!(
        screen(&d).contains("Cannot rename: session uses a newer format version (read-only)."),
        "{}",
        screen(&d)
    );
    d.kernel.rename_error = None;
    d.event(key(KeyCode::Esc));

    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    assert!(resumed(&d).is_empty());
    assert!(
        screen(&d).contains("Session uses format v2 (read-only); upgrade metacodes to resume."),
        "{}",
        screen(&d)
    );
    d.event(ctrl('r'));
    assert!(
        d.state
            .resume_picker
            .as_ref()
            .and_then(|p| p.renaming.as_ref())
            .is_none()
    );
    assert!(
        screen(&d)
            .contains("Session uses format v2 (read-only); upgrade metacodes before renaming."),
        "{}",
        screen(&d)
    );
}

#[test]
fn typing_in_the_picker_shows_the_match_count_and_ctrl_w_shift_tab_edit_the_request() {
    let mut d = with_two_sessions("");
    send(&mut d, "/resume");
    d.event(Event::Paste("fix the".into()));
    assert!(
        screen(&d).contains("1 match — keep typing, press enter, or Ctrl+R to rename"),
        "{}",
        screen(&d)
    );
    d.event(ctrl('w'));
    assert_eq!(
        d.state.resume_picker.as_ref().map(|p| p.query.as_str()),
        Some("fix ")
    );
    d.event(ctrl('w'));
    assert_eq!(
        d.state.resume_picker.as_ref().map(|p| p.query.as_str()),
        Some("")
    );
    assert!(d.kernel.calls.iter().any(|c| matches!(
        c,
        Call::ListSessionsQuery(q) if q.query == "fix "
    )));

    d.event(Event::Key(KeyEvent::new(
        KeyCode::BackTab,
        KeyModifiers::SHIFT,
    )));
    assert!(
        d.rows().iter().any(|r| r.contains("[metawork]")),
        "{:#?}",
        d.rows()
    );
    assert!(d.kernel.calls.iter().any(|c| matches!(
        c,
        Call::ListSessionsQuery(q) if q.source == "metawork"
    )));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::BackTab,
        KeyModifiers::SHIFT,
    )));
    assert!(d.rows().iter().any(|r| r.contains("[metacodes]")));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::BackTab,
        KeyModifiers::SHIFT,
    )));
    assert!(d.rows().iter().any(|r| r.contains("[All]")));
}

#[test]
fn the_exit_hint_target_falls_back_to_a_bare_resume_when_the_label_cannot_be_used() {
    use metacodes_tui::app::sessions::hint_target;
    let listing = serde_json::json!({
        "project_dir": "/p",
        "sessions": [
            {"session_id": FIRST, "title": "fix the build", "display_label": "fix the build", "creator_product": "metacodes"},
            {"session_id": SECOND, "title": "", "display_label": ""},
        ]
    })
    .to_string();
    let unique = |q: &str| (q == "fix the build").then(|| FIRST.to_string());
    assert_eq!(hint_target(FIRST, Some(&listing), unique), "fix the build");
    let scoped = |q: &str| (q == "fix the build [metacodes]").then(|| FIRST.to_string());
    assert_eq!(
        hint_target(FIRST, Some(&listing), scoped),
        "fix the build [metacodes]"
    );
    let ambiguous = |_: &str| Some(SECOND.to_string());
    assert_eq!(hint_target(FIRST, Some(&listing), ambiguous), "");
    assert_eq!(hint_target(SECOND, Some(&listing), unique), "");
    assert_eq!(hint_target(FIRST, Some("not json"), unique), "");
    assert_eq!(hint_target(FIRST, None, unique), "");
    assert_eq!(
        hint_target("cccc00000000000000000003", Some(&listing), unique),
        ""
    );
}

#[test]
fn a_message_typed_while_the_resume_waits_for_the_reply_is_not_sent_into_the_resumed_session() {
    let mut d = with_two_sessions("assistant working\nend\nawait-input\nassistant next\nend\n");
    send(&mut d, "go");
    assert!(d.state.is_generating());
    send(&mut d, "/resume");
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    assert!(resumed(&d).is_empty());
    send(&mut d, "meant for the old session");
    assert_eq!(
        d.state
            .queued
            .iter()
            .map(|q| q.text.as_str())
            .collect::<Vec<_>>(),
        vec!["/resume (untitled session)", "meant for the old session"]
    );
    d.advance(4);
    assert!(!d.state.is_generating());
    assert_eq!(resumed(&d), vec![SECOND.to_string()]);
    d.event(Event::Tick);
    d.advance(4);
    assert!(d.state.queued.is_empty(), "{:#?}", d.state.queued);
    assert!(
        !d.kernel
            .inputs
            .iter()
            .any(|t| t.contains("meant for the old session")),
        "{:#?}",
        d.kernel.inputs
    );
    assert!(
        !d.kernel
            .submitted
            .iter()
            .any(|(_, t)| t.contains("meant for the old session")),
        "{:#?}",
        d.kernel.submitted
    );
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.text == "meant for the old session was cancelled"),
        "{}",
        screen(&d)
    );
}

#[test]
fn ctrl_r_on_a_session_whose_first_prompt_had_several_lines_starts_from_a_clean_title() {
    let mut d = driver("");
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {"session_id": FIRST, "title": "fix the build\nthen\trun the tests", "model": "m1", "last_modified_ns": ns_ago(60), "message_count": 4},
            ]
        })
        .to_string(),
    );
    send(&mut d, "/resume");
    d.event(ctrl('r'));
    let draft = d
        .state
        .resume_picker
        .as_ref()
        .and_then(|p| p.renaming.as_ref())
        .expect("rename draft");
    assert_eq!(draft.input, "fix the build then run the tests");
    assert_eq!(draft.hint, None);
    assert!(!screen(&d).contains("control characters"), "{}", screen(&d));
    d.event(key(KeyCode::Enter));
    assert!(d.kernel.calls.iter().any(|c| matches!(
        c,
        Call::RenameSession { custom_title, .. } if custom_title == "fix the build then run the tests"
    )));
}

#[test]
fn a_rename_to_only_spaces_or_text_direction_marks_is_refused_with_its_own_hint() {
    let mut d = with_two_sessions("");
    send(&mut d, "/resume");
    d.event(ctrl('r'));
    d.event(ctrl('u'));
    d.event(Event::Paste("   \u{3000} ".into()));
    d.event(key(KeyCode::Enter));
    assert!(
        screen(&d).contains("Title cannot be only spaces."),
        "{}",
        screen(&d)
    );
    d.event(ctrl('u'));
    d.event(Event::Paste("abc\u{202E}def".into()));
    assert!(
        screen(&d).contains("Title cannot contain text-direction characters."),
        "{}",
        screen(&d)
    );
    d.event(key(KeyCode::Enter));
    assert!(
        !d.kernel
            .calls
            .iter()
            .any(|c| matches!(c, Call::RenameSession { .. })),
        "{:#?}",
        d.kernel.calls
    );
    d.event(ctrl('u'));
    d.event(key(KeyCode::Enter));
    assert!(d.kernel.calls.iter().any(|c| matches!(
        c,
        Call::RenameSession { custom_title, .. } if custom_title.is_empty()
    )));
}

#[test]
fn resume_with_text_during_a_reply_opens_the_prefilled_picker_at_once() {
    let mut d = with_two_sessions("assistant working\nend\n");
    send(&mut d, "go");
    assert!(d.state.is_generating());
    send(&mut d, "/resume fix");
    assert_eq!(
        d.state.resume_picker.as_ref().map(|p| p.query.as_str()),
        Some("fix")
    );
    assert!(screen(&d).contains(TITLE), "{}", screen(&d));
    assert!(
        !screen(&d).contains("will run when this reply finishes"),
        "{}",
        screen(&d)
    );
    assert!(d.state.queued.is_empty(), "{:#?}", d.state.queued);
}

#[test]
fn a_resume_the_engine_refuses_shows_its_reason() {
    let mut d = driver("");
    d.kernel.sessions_json = Some(listing("fix the build"));
    send(&mut d, "/resume");
    d.event(key(KeyCode::Enter));
    assert_eq!(resumed(&d), vec![FIRST.to_string()]);
    assert!(
        d.state.transcript.cells().iter().any(|c| c.text
            == "Could not open 'fix the build': session not found, or it cannot be read; check permissions. You are still in the session you had open."),
        "{}",
        screen(&d)
    );
}

#[test]
fn a_bare_resume_at_startup_whose_listing_fails_says_why_and_waits_for_a_choice() {
    let mut d = driver("");
    d.kernel.open_resume_picker = true;
    start_up(&mut d);
    assert!(d.state.resume_picker.is_some());
    assert!(
        screen(&d).contains("Could not list saved sessions: Unsupported."),
        "{}",
        screen(&d)
    );
    assert!(
        screen(&d).contains("Press enter to try again, or esc to start a new session."),
        "{}",
        screen(&d)
    );
    assert!(
        !screen(&d).contains(metacodes_tui::app::sessions::EMPTY),
        "{}",
        screen(&d)
    );
    d.event(key(KeyCode::Char('h')));
    d.event(key(KeyCode::Enter));
    assert!(d.state.resume_picker.is_some());
    assert!(d.kernel.inputs.is_empty(), "{:#?}", d.kernel.inputs);
    d.event(key(KeyCode::Backspace));
    d.kernel.sessions_json = Some(listing("fix the build"));
    d.event(key(KeyCode::Enter));
    assert!(screen(&d).contains("fix the build"), "{}", screen(&d));
    assert!(!screen(&d).contains("Could not list"), "{}", screen(&d));
    assert!(resumed(&d).is_empty());
    d.event(key(KeyCode::Esc));
    assert!(d.state.resume_picker.is_none());
    assert!(
        screen(&d).contains("Started a new session."),
        "{}",
        screen(&d)
    );
}

#[test]
fn a_slash_resume_whose_listing_fails_says_why_without_the_engine_call_name() {
    let mut d = driver("");
    send(&mut d, "/resume");
    assert!(d.state.resume_picker.is_none());
    let mut unreadable = driver("");
    unreadable.kernel.sessions_json = Some("not a listing".into());
    send(&mut unreadable, "/resume");
    assert!(unreadable.state.resume_picker.is_none());
    for d in [&d, &unreadable] {
        let cells = d.state.transcript.cells();
        let failure = cells
            .iter()
            .find(|c| c.text.starts_with("Could not list saved sessions: "))
            .unwrap_or_else(|| panic!("{}", screen(d)));
        assert_eq!(failure.kind, CellKind::ResultDanger, "{}", screen(d));
        assert!(
            !cells.iter().any(|c| c.text.contains("listSessions")),
            "{}",
            screen(d)
        );
    }
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.text == "Could not list saved sessions: Unsupported."),
        "{}",
        screen(&d)
    );
}

#[test]
fn an_untitled_session_uses_the_engine_placeholder_in_the_picker_but_never_in_the_tab() {
    use metacodes_tui::app::sessions;
    assert_eq!(sessions::NO_TITLE, "(untitled session)");
    let untitled = sessions::SessionEntry {
        session_id: SECOND.into(),
        display_label: "(untitled session)".into(),
        ..Default::default()
    };
    assert_eq!(sessions::title(&untitled), "(untitled session)");
    assert_eq!(sessions::session_title(&untitled), None);
    let bare = sessions::SessionEntry {
        session_id: SECOND.into(),
        ..Default::default()
    };
    assert_eq!(sessions::title(&bare), "(untitled session)");

    let mut d = driver("await-input\nassistant done\nend\n");
    finish_first_turn(&mut d, "hello");
    d.kernel
        .pending_poll_events
        .push_back(metacodes_tui::kernel::CoreEvent::SessionTitleUpdated(
            metacodes_tui::kernel::event::SessionTitleUpdated {
                session_id: FIRST.into(),
                title: String::new(),
                display_label: "(untitled session)".into(),
                title_source: "guess".into(),
            },
        ));
    d.event(Event::Tick);
    assert_eq!(d.state.session_title, None);
}

#[test]
fn a_foreign_source_name_is_cleaned_before_it_reaches_the_terminal() {
    let mut d = driver("");
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {"session_id": FIRST, "title": "imported", "creator_product": "other\u{1b}]0;pwn\u{7}\u{1b}[31mtool", "model": "m1", "last_modified_ns": ns_ago(60), "message_count": 4},
            ]
        })
        .to_string(),
    );
    send(&mut d, "/resume");
    let rows = d.rows();
    let row = row_with(&rows, "imported");
    assert!(row.contains("othertool"), "{row:?}");
    assert!(!row.contains("pwn") && !row.contains("[31m"), "{row:?}");
    let listing =
        metacodes_tui::app::sessions::parse(d.kernel.sessions_json.as_deref().unwrap()).unwrap();
    assert_eq!(listing[0].effective_source(), "othertool");
    let report = metacodes_tui::app::sessions::report(&metacodes_tui::app::sessions::Picker::new(
        listing,
        metacodes_tui::app::sessions::now_ns(),
    ));
    assert!(
        !report.contains('\u{1b}') && !report.contains("pwn"),
        "{report:?}"
    );
}

#[test]
fn startup_picker_ctrl_c_quits_instead_of_starting_a_new_session() {
    use metacodes_tui::app::Effect;
    use metacodes_tui::app::load_failure::Start;
    use metacodes_tui::app::sessions;

    let mut d = driver("");
    d.state.start = Start::Choosing(None);
    d.state.resume_picker = Some(sessions::Picker::new(Vec::new(), sessions::now_ns()));
    let fx = sessions::key(
        &mut d.state,
        KeyEvent::new(KeyCode::Char('c'), KeyModifiers::CONTROL),
    );
    assert!(d.state.resume_picker.is_none());
    assert!(fx.iter().any(|e| matches!(e, Effect::Quit)), "{fx:?}");

    let mut d_esc = driver("");
    d_esc.state.start = Start::Choosing(None);
    d_esc.state.resume_picker = Some(sessions::Picker::new(Vec::new(), sessions::now_ns()));
    let fx_esc = sessions::key(
        &mut d_esc.state,
        KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE),
    );
    assert!(
        !fx_esc.iter().any(|e| matches!(e, Effect::Quit)),
        "{fx_esc:?}"
    );
    assert_eq!(d_esc.state.start, Start::Settled);

    let mut d_open = driver("");
    d_open.state.start = Start::Settled;
    d_open.state.resume_picker = Some(sessions::Picker::new(Vec::new(), sessions::now_ns()));
    let fx_open = sessions::key(
        &mut d_open.state,
        KeyEvent::new(KeyCode::Char('c'), KeyModifiers::CONTROL),
    );
    assert!(
        !fx_open.iter().any(|e| matches!(e, Effect::Quit)),
        "{fx_open:?}"
    );
    assert!(d_open.state.resume_picker.is_none());
}

#[test]
fn checkpoint_resource_limit_shows_readable_guidance() {
    use metacodes_tui::kernel::KernelMsg;
    use metacodes_tui::kernel::RunEnd;
    use metacodes_tui::kernel::RunOutcome;
    use metacodes_tui::kernel::StopReason;

    let mut d = driver("");
    d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd {
        outcome: RunOutcome::Completed,
        error: None,
        stop: Some(StopReason::CheckpointResourceLimit),
        turns: 1,
        tool_calls: 0,
    })));
    let shown = screen(&d);
    assert!(
        shown.contains("checkpoint size limit"),
        "expected readable message, got: {shown}"
    );
    assert!(
        !shown.contains("CheckpointResourceLimit"),
        "should not leak raw stop name: {shown}"
    );
}

#[test]
fn all_folders_picker_shows_current_first_other_folders_and_metawork_auto_labels() {
    use metacodes_tui::l10n::Lang;

    let other_dir = tempfile::tempdir().unwrap();
    let other_path = other_dir.path().display().to_string();
    let mw_backfilled =
        "/Users/tester/Library/Application Support/MetaWork/Data/workspaces/ws-random-9876";

    let mut d = Driver::new("", 120, 24, Path::new("/work/project"));
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p/current",
            "sessions": [
                {
                    "session_id": FIRST,
                    "title": "current task",
                    "model": "m1",
                    "last_modified_ns": ns_ago(3600),
                    "message_count": 2,
                    "in_current_folder": true
                }
            ]
        })
        .to_string(),
    );
    d.kernel.all_sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p/current",
            "sessions": [
                {
                    "session_id": "cccc00000000000000000003",
                    "title": "other folder task",
                    "model": "m2",
                    "last_modified_ns": ns_ago(60),
                    "message_count": 5,
                    "folder": other_path,
                    "folder_source": "recorded",
                    "in_current_folder": false
                },
                {
                    "session_id": FIRST,
                    "title": "current task",
                    "model": "m1",
                    "last_modified_ns": ns_ago(3600),
                    "message_count": 2,
                    "in_current_folder": true
                },
                {
                    "session_id": "dddd00000000000000000004",
                    "title": "metawork auto fresh",
                    "creator_product": "metawork",
                    "model": "m3",
                    "last_modified_ns": ns_ago(120),
                    "message_count": 3,
                    "folder": "/tmp/mw/ws-fresh-1234",
                    "folder_source": "metawork_automatic",
                    "in_current_folder": false
                },
                {
                    "session_id": "eeee00000000000000000005",
                    "title": "metawork auto backfilled",
                    "creator_product": "metawork",
                    "model": "m3",
                    "last_modified_ns": ns_ago(180),
                    "message_count": 4,
                    "folder": mw_backfilled,
                    "folder_source": "recorded",
                    "in_current_folder": false
                }
            ]
        })
        .to_string(),
    );

    send(&mut d, "/resume");
    let picker = d.state.resume_picker.as_ref().unwrap();
    assert_eq!(picker.sessions.len(), 4);
    assert_eq!(picker.sessions[0].session_id, FIRST);
    assert!(picker.sessions[0].in_current_folder);
    assert!(!picker.sessions[1].in_current_folder);

    let rows_en = metacodes_tui::l10n::with(Lang::En, || d.rows());
    let current_idx = rows_en
        .iter()
        .position(|r| r.contains("current task"))
        .unwrap();
    let other_idx = rows_en
        .iter()
        .position(|r| r.contains("other folder task"))
        .unwrap();
    assert!(current_idx < other_idx, "{rows_en:#?}");
    let mw_fresh_row = row_with(&rows_en, "metawork auto fresh");
    assert!(
        mw_fresh_row.contains("MetaWork (no folder)"),
        "{mw_fresh_row:?}"
    );
    assert!(!mw_fresh_row.contains("ws-fresh-1234"), "{mw_fresh_row:?}");
    let mw_back_row = row_with(&rows_en, "metawork auto backfilled");
    assert!(
        mw_back_row.contains("MetaWork (no folder)"),
        "{mw_back_row:?}"
    );
    assert!(!mw_back_row.contains("ws-random-9876"), "{mw_back_row:?}");

    let rows_zh = metacodes_tui::l10n::with(Lang::ZhCn, || d.rows());
    let mw_zh_row = row_with(&rows_zh, "metawork auto fresh");
    assert!(
        mw_zh_row.contains("MetaWork（未选文件夹）"),
        "{mw_zh_row:?}"
    );
    assert!(!mw_zh_row.contains("ws-fresh-1234"), "{mw_zh_row:?}");
}

#[test]
fn background_all_sessions_arrival_preserves_selection_without_jumping() {
    let other_dir = tempfile::tempdir().unwrap();
    let mut d = with_two_sessions("");
    d.kernel.defer_all_sessions = true;
    d.kernel.all_sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {"session_id": FIRST, "title": "fix the build", "model": "m1", "last_modified_ns": ns_ago(300), "message_count": 4, "in_current_folder": true},
                {"session_id": SECOND, "title": "", "model": "model-two", "last_modified_ns": ns_ago(3600), "message_count": 2, "in_current_folder": true},
                {"session_id": "cccc00000000000000000003", "title": "other task", "model": "m3", "last_modified_ns": ns_ago(60), "message_count": 1, "folder": other_dir.path().display().to_string(), "folder_source": "recorded", "in_current_folder": false},
            ]
        })
        .to_string(),
    );

    send(&mut d, "/resume");
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.resume_picker.as_ref().unwrap().sel, 1);

    d.kernel.deliver_all_sessions();
    d.drain();

    let picker = d.state.resume_picker.as_ref().unwrap();
    assert_eq!(picker.sessions.len(), 3);
    assert_eq!(picker.sel, 1);
    assert_eq!(picker.sessions[picker.sel].session_id, SECOND);
}

#[test]
fn other_folder_selection_confirms_cancels_switches_and_clears_session_rules() {
    use metacodes_tui::l10n::Lang;

    let other_dir = tempfile::tempdir().unwrap();
    let other_path = other_dir.path().display().to_string();
    let other_id = "cccc00000000000000000003";

    let mut d = Driver::new("", 120, 24, Path::new("/work/project"));
    d.state
        .session_rules
        .allow
        .push("Bash(echo from-folder-a)".into());
    d.kernel.sessions_json =
        Some(serde_json::json!({ "project_dir": "/p", "sessions": [] }).to_string());
    d.kernel.all_sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {
                    "session_id": other_id,
                    "title": "remote task",
                    "model": "m2",
                    "last_modified_ns": ns_ago(60),
                    "message_count": 2,
                    "folder": other_path,
                    "folder_source": "recorded",
                    "in_current_folder": false
                }
            ]
        })
        .to_string(),
    );
    d.kernel.saved_sessions.insert(
        other_id.into(),
        vec![
            saved("user", "hello from folder b"),
            saved("assistant", "hi b"),
        ],
    );

    send(&mut d, "/resume");
    d.event(key(KeyCode::Enter));
    assert!(d.kernel.switched_folders.is_empty());
    assert!(
        d.state
            .resume_picker
            .as_ref()
            .unwrap()
            .confirm_folder
            .is_some()
    );

    let confirm_en = metacodes_tui::l10n::with(Lang::En, || screen(&d));
    assert!(confirm_en.contains("Continue in "), "{confirm_en}");
    let confirm_zh = metacodes_tui::l10n::with(Lang::ZhCn, || screen(&d));
    assert!(confirm_zh.contains("里继续？"), "{confirm_zh}");

    d.event(key(KeyCode::Char('n')));
    assert!(
        d.state
            .resume_picker
            .as_ref()
            .unwrap()
            .confirm_folder
            .is_none()
    );
    assert!(d.kernel.switched_folders.is_empty());

    d.event(key(KeyCode::Enter));
    d.event(key(KeyCode::Char('y')));
    assert!(d.state.resume_picker.is_none());
    assert_eq!(d.kernel.switched_folders.len(), 1);
    assert_eq!(d.kernel.switched_folders[0].0, other_dir.path());
    assert_eq!(d.kernel.switched_folders[0].1.id, other_id);
    assert_eq!(d.state.info.cwd, other_path);
    assert!(d.state.session_rules.allow.is_empty());
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.text.contains("hello from folder b"))
    );
}

#[test]
fn deleted_and_unknown_other_folders_are_refused_and_failed_switch_keeps_origin() {
    let missing_dir = tempfile::tempdir().unwrap();
    let missing_path = missing_dir.path().display().to_string();
    drop(missing_dir);

    let live_dir = tempfile::tempdir().unwrap();
    let live_path = live_dir.path().display().to_string();

    let mut d = Driver::new("", 120, 24, Path::new("/work/origin"));
    let origin_cwd = d.state.info.cwd.clone();
    d.kernel.sessions_json =
        Some(serde_json::json!({ "project_dir": "/p", "sessions": [] }).to_string());
    d.kernel.all_sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {
                    "session_id": "aaaa00000000000000000011",
                    "title": "deleted folder session",
                    "model": "m1",
                    "last_modified_ns": ns_ago(60),
                    "message_count": 1,
                    "folder": missing_path,
                    "folder_source": "recorded",
                    "in_current_folder": false
                },
                {
                    "session_id": "bbbb00000000000000000022",
                    "title": "unknown folder session",
                    "model": "m1",
                    "last_modified_ns": ns_ago(120),
                    "message_count": 1,
                    "folder": null,
                    "folder_source": "unknown",
                    "in_current_folder": false
                },
                {
                    "session_id": "cccc00000000000000000033",
                    "title": "broken target session",
                    "model": "m1",
                    "last_modified_ns": ns_ago(180),
                    "message_count": 1,
                    "folder": live_path,
                    "folder_source": "recorded",
                    "in_current_folder": false
                }
            ]
        })
        .to_string(),
    );

    send(&mut d, "/resume");
    d.event(key(KeyCode::Enter));
    assert!(
        d.state
            .resume_picker
            .as_ref()
            .unwrap()
            .confirm_folder
            .is_none()
    );
    assert!(
        d.state
            .resume_picker
            .as_ref()
            .unwrap()
            .notice
            .as_deref()
            .is_some_and(|n| n.contains("no longer exists")),
        "{:?}",
        d.state.resume_picker.as_ref().unwrap().notice
    );

    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    assert!(
        d.state
            .resume_picker
            .as_ref()
            .unwrap()
            .confirm_folder
            .is_none()
    );
    assert!(
        d.state
            .resume_picker
            .as_ref()
            .unwrap()
            .notice
            .as_deref()
            .is_some_and(|n| n.contains("folder path is unknown")),
        "{:?}",
        d.state.resume_picker.as_ref().unwrap().notice
    );

    d.kernel.switch_folder_error = Some("invalid settings.json".into());
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    d.event(key(KeyCode::Enter));
    assert!(d.state.resume_picker.is_none());
    assert_eq!(d.state.info.cwd, origin_cwd);
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.kind == CellKind::ResultDanger && c.text.contains("invalid settings.json"))
    );
}

#[test]
fn search_query_filters_across_all_folders() {
    let other_dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 120, 24, Path::new("/work/project"));
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {"session_id": FIRST, "title": "local alpha", "model": "m1", "last_modified_ns": ns_ago(60), "message_count": 2, "in_current_folder": true}
            ]
        })
        .to_string(),
    );
    d.kernel.all_sessions_json = Some(
        serde_json::json!({
            "project_dir": "/p",
            "sessions": [
                {"session_id": FIRST, "title": "local alpha", "model": "m1", "last_modified_ns": ns_ago(60), "message_count": 2, "in_current_folder": true},
                {"session_id": SECOND, "title": "needle remote beta", "model": "m2", "last_modified_ns": ns_ago(120), "message_count": 3, "folder": other_dir.path().display().to_string(), "folder_source": "recorded", "in_current_folder": false}
            ]
        })
        .to_string(),
    );

    send(&mut d, "/resume");
    d.event(Event::Paste("needle".into()));
    let picker = d.state.resume_picker.as_ref().unwrap();
    assert_eq!(picker.sessions.len(), 1);
    assert_eq!(picker.sessions[0].session_id, SECOND);
}

#[test]
fn unlisted_line_hides_list_sessions_and_internal_engine_error_names() {
    use metacodes_tui::app::sessions::unlisted_line;

    assert_eq!(
        unlisted_line("listSessions failed: CoreError: core error: ReadFailed"),
        "Could not list saved sessions: its saved files could not be opened; check that you may read and write them."
    );
    assert_eq!(
        unlisted_line("listSessions failed: AccessDenied"),
        "Could not list saved sessions: no permission to read or write its saved files."
    );
    assert_eq!(
        unlisted_line("list_sessions slot missing"),
        "Could not list saved sessions: please try again."
    );
    assert_eq!(
        unlisted_line("CoreError: core error: OutOfMemory"),
        "Could not list saved sessions: please try again."
    );
    assert_eq!(
        unlisted_line("Unsupported"),
        "Could not list saved sessions: Unsupported."
    );
    assert_eq!(
        unlisted_line("no session list"),
        "Could not list saved sessions: no session list."
    );
    let bidi = unlisted_line("listSessions failed: bad \u{202E}error");
    assert!(!bidi.contains('\u{202E}'), "{bidi:?}");
    assert!(!bidi.contains("listSessions"), "{bidi:?}");
    assert_eq!(bidi, "Could not list saved sessions: bad error.");
    assert_eq!(
        unlisted_line("listSessions failed: \u{202E}CoreError: core error: OutOfMemory"),
        "Could not list saved sessions: please try again."
    );
}

#[test]
fn resume_clears_queued_messages_and_pending_skill_changes() {
    use metacodes_tui::app::Queued;
    use metacodes_tui::app::skills::SkillState;

    let mut d = with_two_sessions("");
    d.state.queued.push(Queued {
        local: 1,
        text: "stale queued message".into(),
        sent: false,
        input_id: None,
    });
    d.state
        .pending_skill_changes
        .push(("old-skill".into(), SkillState::Off));
    send(&mut d, "/resume");
    d.event(key(KeyCode::Enter));
    assert_eq!(resumed(&d), vec![FIRST.to_string()]);
    assert!(d.state.queued.is_empty());
    assert!(d.state.pending_skill_changes.is_empty());
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.text.contains("stale queued message")),
        "{}",
        screen(&d)
    );
}

#[test]
fn picker_supports_paging_home_end_ctrl_np_and_keeps_jk_for_filtering() {
    let mut d = driver("");
    let sessions: Vec<serde_json::Value> = (0..25)
        .map(|i| {
            serde_json::json!({
                "session_id": format!("cccc{i:020}"),
                "title": if i == 5 { "jira ticket".to_string() } else { format!("session number {i:02}") },
                "model": "m",
                "last_modified_ns": ns_ago(60 * (i + 1)),
                "message_count": 2,
            })
        })
        .collect();
    d.kernel.sessions_json =
        Some(serde_json::json!({"project_dir": "/p", "sessions": sessions}).to_string());
    send(&mut d, "/resume");
    let sel = |d: &Driver| d.state.resume_picker.as_ref().expect("picker").sel;
    assert_eq!(sel(&d), 0);
    d.event(key(KeyCode::PageDown));
    assert_eq!(sel(&d), 10);
    d.event(key(KeyCode::PageUp));
    assert_eq!(sel(&d), 0);
    d.event(key(KeyCode::End));
    assert_eq!(sel(&d), 24);
    d.event(key(KeyCode::Home));
    assert_eq!(sel(&d), 0);
    d.event(ctrl('n'));
    assert_eq!(sel(&d), 1);
    d.event(ctrl('p'));
    assert_eq!(sel(&d), 0);
    d.event(key(KeyCode::Char('j')));
    d.event(key(KeyCode::Char('k')));
    assert_eq!(
        d.state.resume_picker.as_ref().map(|p| p.query.as_str()),
        Some("jk")
    );
    d.event(key(KeyCode::Esc));
    assert!(d.state.resume_picker.is_some());
    assert_eq!(
        d.state.resume_picker.as_ref().map(|p| p.query.as_str()),
        Some("")
    );
}

#[test]
fn route_refresh_updates_footer_model_on_resume_and_respects_epoch_and_unbound() {
    use metacodes_tui::app::Effect;
    use metacodes_tui::app::calls;
    use metacodes_tui::app::sessions;
    use metacodes_tui::kernel::Reply;

    let mut d = with_two_sessions("");
    let fx = sessions::resumed(&mut d.state, "/resume fix the build", &[], false);
    assert!(
        fx.iter()
            .any(|e| matches!(e, Effect::Kernel(calls::Ask::RouteRefresh { epoch }) if *epoch == d.state.session_epoch)),
        "{fx:?}"
    );
    let epoch = d.state.session_epoch;
    let route_json = serde_json::json!({
        "model": "gpt-5",
        "model_line": "gpt-5 · openai",
        "offer": "offer-gpt-5",
        "provider": "OpenAI",
        "provider_id": "openai",
        "model_id": "gpt-5",
        "endpoint": "https://api.openai.com/v1/responses",
        "credential": "api key",
        "metask_sign_in": false,
        "effort": "high",
        "preset": null,
        "failure_route": null,
    })
    .to_string();
    let stale_fx = calls::reply(
        &mut d.state,
        calls::Ask::RouteRefresh {
            epoch: epoch.wrapping_sub(1),
        },
        Ok(Reply::Json(route_json.clone())),
    );
    assert!(stale_fx.is_empty());
    assert_ne!(d.state.info.model, "gpt-5");

    let live_fx = calls::reply(
        &mut d.state,
        calls::Ask::RouteRefresh { epoch },
        Ok(Reply::Json(route_json)),
    );
    assert!(
        live_fx.iter().any(|e| matches!(e, Effect::Redraw)),
        "{live_fx:?}"
    );
    assert_eq!(d.state.info.model, "gpt-5");
    assert_eq!(d.state.info.model_line, "gpt-5 · openai");
    assert_eq!(d.state.route_provider.as_deref(), Some("OpenAI"));
    assert_eq!(d.state.offer_in_use.as_deref(), Some("offer-gpt-5"));

    d.state.set_unbound(Some("no model".into()));
    let empty_route = serde_json::json!({
        "model": "",
        "model_line": "no model set",
        "offer": null,
        "provider": null,
        "provider_id": null,
        "model_id": null,
        "endpoint": null,
        "credential": null,
        "metask_sign_in": false,
        "effort": null,
        "preset": null,
        "failure_route": null,
    })
    .to_string();
    let unbound_fx = calls::reply(
        &mut d.state,
        calls::Ask::RouteRefresh { epoch },
        Ok(Reply::Json(empty_route)),
    );
    assert!(unbound_fx.is_empty());
    assert_eq!(d.state.info.unbound.as_deref(), Some("no model"));
}

#[test]
fn diverged_session_renders_english_and_chinese_markers_and_line_report_while_omitted_defaults_to_false()
 {
    use metacodes_tui::l10n::Lang;

    let third = "cccc00000000000000000003";
    let mut d = Driver::new("", 100, 24, Path::new("/work/project"));
    let payload = serde_json::json!({
        "project_dir": "/p",
        "sessions": [
            {
                "session_id": FIRST,
                "title": "diverged build",
                "model": "m1",
                "last_modified_ns": ns_ago(60),
                "message_count": 4,
                "diverged": true
            },
            {
                "session_id": SECOND,
                "title": "legacy kernel entry",
                "model": "m2",
                "last_modified_ns": ns_ago(120),
                "message_count": 2
            },
            {
                "session_id": third,
                "title": "explicit clean",
                "model": "m3",
                "last_modified_ns": ns_ago(180),
                "message_count": 3,
                "diverged": false
            }
        ]
    })
    .to_string();
    d.kernel.sessions_json = Some(payload.clone());

    send(&mut d, "/resume");

    let rows_en = metacodes_tui::l10n::with(Lang::En, || d.rows());
    let first_en = row_with(&rows_en, "diverged build");
    assert!(
        first_en.contains("diverged build [older copy differs]"),
        "{first_en:?}"
    );
    let second_en = row_with(&rows_en, "legacy kernel entry");
    assert!(!second_en.contains("[older copy differs]"), "{second_en:?}");
    let third_en = row_with(&rows_en, "explicit clean");
    assert!(!third_en.contains("[older copy differs]"), "{third_en:?}");

    let rows_zh = metacodes_tui::l10n::with(Lang::ZhCn, || d.rows());
    let first_zh = row_with(&rows_zh, "diverged build");
    assert!(
        first_zh.contains("diverged build [旧目录有不同内容]"),
        "{first_zh:?}"
    );
    let second_zh = row_with(&rows_zh, "legacy kernel entry");
    assert!(!second_zh.contains("[旧目录有不同内容]"), "{second_zh:?}");
    let third_zh = row_with(&rows_zh, "explicit clean");
    assert!(!third_zh.contains("[旧目录有不同内容]"), "{third_zh:?}");

    let parsed = metacodes_tui::app::sessions::parse(&payload).unwrap();
    let report = metacodes_tui::app::sessions::report(&metacodes_tui::app::sessions::Picker::new(
        parsed,
        metacodes_tui::app::sessions::now_ns(),
    ));
    let report_lines: Vec<&str> = report.lines().collect();
    let first_line = report_lines
        .iter()
        .find(|l| l.contains("diverged build"))
        .unwrap();
    assert!(first_line.contains("older copy differs"), "{report}");
    let second_line = report_lines
        .iter()
        .find(|l| l.contains("legacy kernel entry"))
        .unwrap();
    assert!(!second_line.contains("older copy differs"), "{report}");
    let third_line = report_lines
        .iter()
        .find(|l| l.contains("explicit clean"))
        .unwrap();
    assert!(!third_line.contains("older copy differs"), "{report}");
}

#[test]
fn selecting_diverged_session_in_resume_picker_opens_current_copy_without_blocking_or_side_effects()
{
    use metacodes_tui::l10n::Lang;

    let temp = tempfile::tempdir().unwrap();
    let legacy_copy = temp.path().join("legacy-transcript.jsonl");
    let migration_state = temp.path().join(".migration-state");
    std::fs::write(&legacy_copy, "legacy copy content stays untouched\n").unwrap();
    std::fs::write(
        &migration_state,
        format!(
            "metacodes-session-migration-v1\ndiverged={FIRST}:{}\n",
            legacy_copy.display()
        ),
    )
    .unwrap();

    let mut d = Driver::new("", 100, 24, temp.path());
    d.kernel.sessions_json = Some(
        serde_json::json!({
            "project_dir": temp.path().display().to_string(),
            "sessions": [
                {
                    "session_id": FIRST,
                    "title": "diverged build",
                    "model": "m1",
                    "last_modified_ns": ns_ago(60),
                    "message_count": 2,
                    "diverged": true
                },
                {
                    "session_id": SECOND,
                    "title": "clean build",
                    "model": "m2",
                    "last_modified_ns": ns_ago(120),
                    "message_count": 2,
                    "diverged": false
                }
            ]
        })
        .to_string(),
    );
    d.kernel.saved_sessions.insert(
        FIRST.into(),
        vec![
            saved("user", "question in current shared copy"),
            saved("assistant", "answer in current shared copy"),
        ],
    );

    send(&mut d, "/resume");

    let rows_zh = metacodes_tui::l10n::with(Lang::ZhCn, || d.rows());
    let first_zh = row_with(&rows_zh, "diverged build");
    assert!(
        first_zh.contains("diverged build [旧目录有不同内容]"),
        "{first_zh:?}"
    );

    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('r'),
        KeyModifiers::CONTROL,
    )));
    assert!(d.state.resume_picker.as_ref().unwrap().renaming.is_some());
    d.event(key(KeyCode::Esc));

    d.event(key(KeyCode::Enter));
    assert!(d.state.resume_picker.is_none());
    assert_eq!(resumed(&d), vec![FIRST.to_string()]);
    assert_eq!(
        d.kernel.calls,
        vec![
            Call::ListSessionsQuery(metacodes_tui::kernel::SessionListQuery::default()),
            Call::Resume(FIRST.into()),
            Call::Goal(metacodes_tui::kernel::GoalCall::Get),
            Call::Json(metacodes_tui::kernel::Slot::Describe, "{}".into()),
        ]
    );
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.text.contains("question in current shared copy")),
        "{}",
        screen(&d)
    );
    assert_eq!(
        std::fs::read_to_string(&legacy_copy).unwrap(),
        "legacy copy content stays untouched\n"
    );
    assert!(
        std::fs::read_to_string(&migration_state)
            .unwrap()
            .contains(&format!("diverged={FIRST}:"))
    );
}
