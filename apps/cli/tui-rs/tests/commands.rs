mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::CompactOutcome;
use metacodes_tui::kernel::CompactReport;
use metacodes_tui::kernel::event::SavedBlock;
use metacodes_tui::kernel::event::SavedMessage;
use metacodes_tui::transcript::CellKind;

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn ctrl(c: char) -> Event {
    Event::Key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::CONTROL))
}

fn driver(script: &str) -> Driver {
    Driver::new(script, 80, 24, Path::new("/work/project"))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(key(KeyCode::Enter));
}

fn last(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

fn screen(d: &Driver) -> String {
    d.rows().join("\n")
}

fn later(d: &mut Driver, ms: u64) {
    let at = d.state.clock + Duration::from_millis(ms);
    d.state.clock = at;
    d.event(Event::Tick);
}

const CHAT: &str = "user hello there\nthink weighing it\nassistant hi **you**\ntool Read {\"file_path\":\"src/a.rs\"}\nresult line one\\nline two\nend\nawait-input\nassistant second answer\nend\n";

#[test]
fn help_opens_a_pane_with_two_tabs_and_scrolls_the_command_list() {
    let mut d = driver("");
    send(&mut d, "/help");
    let s = screen(&d);
    assert!(s.contains("▔▔▔▔"), "{s}");
    assert!(s.contains("  Help  General  Commands"), "{s}");
    assert!(!s.contains("Custom commands"), "{s}");
    assert!(!s.contains("No custom commands"), "{s}");
    assert!(
        s.contains("  metacodes understands your codebase, makes edits with your"),
        "{s}"
    );
    assert!(s.contains("  Shortcuts"), "{s}");
    assert!(s.contains("! for shell mode"), "{s}");
    assert!(
        s.contains("  ←/→ or tab to switch · ↑/↓ to scroll · Esc to close"),
        "{s}"
    );

    d.event(key(KeyCode::Tab));
    let s = screen(&d);
    assert!(s.contains("  Browse default commands"), "{s}");
    assert!(s.contains("  /add-dir <path>"), "{s}");
    assert!(s.contains("      Add a working directory"), "{s}");
    assert!(s.contains("↓ /"), "{s}");
    assert!(!s.contains("/alias"), "{s}");
    d.event(key(KeyCode::Down));
    let s = screen(&d);
    assert!(s.contains("  ↑ /agents"), "{s}");
    assert!(!s.contains("/add-dir"), "{s}");
    d.event(key(KeyCode::Up));
    assert!(screen(&d).contains("/add-dir <path>"));

    d.event(key(KeyCode::Right));
    let s = screen(&d);
    assert!(s.contains("Shortcuts"), "{s}");
    assert!(!s.contains("No custom commands"), "{s}");
    d.event(key(KeyCode::Left));
    assert!(screen(&d).contains("  Browse default commands"));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::BackTab,
        KeyModifiers::SHIFT,
    )));
    assert!(screen(&d).contains("Shortcuts"));

    d.event(key(KeyCode::Esc));
    assert!(d.state.help_dialog.is_none());
    assert_eq!(
        last(&d),
        (CellKind::ResultDim, "Help dialog dismissed".into())
    );
    let s = screen(&d);
    assert!(s.contains("❯ /help"), "{s}");
    assert!(s.contains("⎿  Help dialog dismissed"), "{s}");
}

#[test]
fn help_takes_no_arguments() {
    let mut d = driver("");
    send(&mut d, "/help me");
    assert_eq!(last(&d).1, "/help takes no arguments");
    assert!(d.state.help_dialog.is_none());
}

fn chat() -> Driver {
    let mut d = driver(CHAT);
    d.advance(7);
    d
}

#[test]
fn ctrl_x_ctrl_o_opens_nothing_and_clears_the_prefix() {
    let mut d = chat();
    d.event(ctrl('x'));
    d.event(ctrl('o'));
    assert!(d.state.viewer.is_none());
    assert!(d.state.picker.is_none());
    assert!(!d.state.ctrl_x);
    assert!(d.state.composer.is_empty());
}

#[test]
fn ctrl_x_then_a_plain_letter_is_consumed_not_typed() {
    let mut d = chat();
    d.event(ctrl('x'));
    d.event(key(KeyCode::Char('a')));
    d.state.clock += std::time::Duration::from_secs(1);
    d.event(Event::Tick);
    assert!(!d.state.ctrl_x);
    assert!(d.state.composer.is_empty(), "{:?}", d.state.composer.text());
}

#[test]
fn ctrl_o_does_not_close_the_transcript_viewer() {
    let mut d = chat();
    send(&mut d, "/transcript");
    assert!(d.state.viewer.is_some());
    d.event(ctrl('o'));
    assert!(d.state.viewer.is_some());
    d.event(key(KeyCode::Char('q')));
    assert!(d.state.viewer.is_none());
}

#[test]
fn the_transcript_viewer_opens_with_details_expanded() {
    let mut d = chat();
    send(&mut d, "/transcript");
    assert!(d.state.viewer.is_some());
    assert!(d.state.picker.is_none());
    let rows = d.rows();
    let s = rows.join("\n");
    assert!(s.contains("❯ hello there"), "{s}");
    assert!(s.contains("  ✻ thinking"), "{s}");
    assert!(s.contains("    weighing it"), "{s}");
    assert!(s.contains("⏺ hi you"), "{s}");
    assert!(s.contains("  ⏺ Read(a.rs)"), "{s}");
    assert!(s.contains("  ⏺ Read(a.rs) ✓ 0.0s"), "{s}");
    assert!(s.contains("✓"), "{s}");
    assert!(s.contains("line two"), "{s}");
    assert_eq!(rows[22], "─".repeat(80));
    assert_eq!(
        rows[23],
        "  Showing detailed transcript · ↑↓ scroll · q / Esc to close"
    );
    d.event(key(KeyCode::Char('q')));
    assert!(d.state.viewer.is_none());
    assert!(screen(&d).contains("Try \"fix typecheck errors\""));
}

#[test]
fn ctrl_x_then_another_key_drops_the_prefix() {
    let mut d = chat();
    d.event(ctrl('x'));
    assert!(d.state.ctrl_x);
    d.event(key(KeyCode::Char('a')));
    assert!(d.state.viewer.is_none());
    assert!(!d.state.ctrl_x);
    d.event(ctrl('o'));
    assert!(d.state.picker.is_some());
}

#[test]
fn transcript_command_opens_the_viewer_and_keys_scroll_it() {
    let mut d = driver("");
    for i in 0..30 {
        let mut q = saved("user", &format!("q{i}"));
        q.index = 2 * i;
        let mut a = saved("assistant", &format!("a{i}"));
        a.index = 2 * i + 1;
        d.kernel.history.push(q);
        d.kernel.history.push(a);
    }
    send(&mut d, "/transcript");
    let viewer = d.state.viewer.as_ref().expect("viewer");
    let max = viewer.max_top(80, 24);
    assert_eq!(viewer.top(80, 24), max);
    d.event(key(KeyCode::Char('g')));
    assert!(screen(&d).starts_with("❯ q0"), "{}", screen(&d));
    d.event(key(KeyCode::Char('j')));
    d.event(key(KeyCode::Char('j')));
    assert!(screen(&d).starts_with("⏺ a0"), "{}", screen(&d));
    d.event(key(KeyCode::Up));
    d.event(key(KeyCode::Char('k')));
    d.event(key(KeyCode::Char('}')));
    assert!(screen(&d).starts_with("❯ q1"), "{}", screen(&d));
    d.event(key(KeyCode::Char('}')));
    assert!(screen(&d).starts_with("❯ q2"));
    d.event(key(KeyCode::Char('{')));
    assert!(screen(&d).starts_with("❯ q1"));
    d.event(key(KeyCode::PageDown));
    d.event(key(KeyCode::Char('G')));
    assert_eq!(d.state.viewer.as_ref().unwrap().top(80, 24), max);
    d.event(key(KeyCode::Char('u')));
    assert_eq!(d.state.viewer.as_ref().unwrap().top(80, 24), max - 11);
    d.event(key(KeyCode::Char('d')));
    assert_eq!(d.state.viewer.as_ref().unwrap().top(80, 24), max);
    d.event(key(KeyCode::Esc));
    assert!(d.state.viewer.is_none());
}

#[test]
fn a_burst_of_transcript_opens_does_not_reopen_the_viewer_at_once() {
    let mut d = chat();
    send(&mut d, "/transcript");
    assert!(d.state.viewer.is_some());
    d.event(key(KeyCode::Esc));
    assert!(d.state.viewer.is_none());
    send(&mut d, "/transcript");
    assert!(
        d.state.viewer.is_none(),
        "queued repeat reopened the viewer"
    );
    later(&mut d, 50);
    send(&mut d, "/transcript");
    assert!(d.state.viewer.is_none(), "within 120 ms of the last close");
    later(&mut d, 200);
    send(&mut d, "/transcript");
    assert!(d.state.viewer.is_some());
}

#[test]
fn the_viewer_names_images_by_type_and_size() {
    let image = SavedMessage {
        role: "user".into(),
        origin: "participant".into(),
        blocks: vec![SavedBlock {
            kind: "image".into(),
            media_type: "image/png".into(),
            data: "QUJDREVGR0g=".into(),
            ..Default::default()
        }],
        ..Default::default()
    };
    let hidden = SavedMessage {
        role: "user".into(),
        origin: "host".into(),
        blocks: vec![SavedBlock {
            kind: "text".into(),
            text: "host note".into(),
            ..Default::default()
        }],
        ..Default::default()
    };
    let viewer = metacodes_tui::app::viewer::Viewer::build(&[image, hidden], 80);
    let text: Vec<String> = viewer
        .doc
        .plain_lines(80)
        .into_iter()
        .map(|l| l.trim_end().to_string())
        .collect();
    assert!(
        text.contains(&"  ❯ [image image/png, 12 bytes base64]".to_string()),
        "{text:#?}"
    );
    assert!(!text.iter().any(|l| l.contains("host note")), "{text:#?}");
}

#[test]
fn retry_reruns_the_last_message() {
    let mut d = driver("await-input\nassistant one\nend\nawait-input\nassistant two\nend\n");
    send(&mut d, "/retry");
    assert_eq!(
        last(&d),
        (CellKind::ResultWarn, "No user message to retry".into())
    );
    assert!(!d.state.is_generating());

    send(&mut d, "first");
    d.advance(2);
    assert!(!d.state.is_generating());
    send(&mut d, "/retry");
    assert!(d.state.is_generating());
    assert_eq!(
        d.kernel.inputs,
        vec!["first".to_string(), "first".to_string()]
    );
    d.advance(2);
    assert!(!d.state.is_generating());
    assert!(d.kernel.calls.contains(&Call::Retry));
}

#[test]
fn edit_lists_messages_and_reruns_from_the_chosen_one() {
    let mut d = driver(
        "await-input\nassistant one\nend\nawait-input\nassistant two\nend\nawait-input\nassistant three\nend\n",
    );
    send(&mut d, "/edit ");
    assert_eq!(last(&d).1, "No messages of yours to edit yet.");
    send(&mut d, "first question\nwith a second line");
    d.advance(2);
    send(&mut d, "second question");
    d.advance(2);
    send(&mut d, "/edit ");
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "     1  first question …\n     3  second question\nusage: /edit <message number> <new text> (`/edit` alone lists the messages you can edit)".into()
        )
    );

    send(&mut d, "/edit 2 nope");
    assert_eq!(
        last(&d),
        (
            CellKind::ResultWarn,
            "edit refused: that message is not one you wrote; only your own messages can be edited (NotUserMessage)".into()
        )
    );
    send(&mut d, "/edit 9 nope");
    assert_eq!(
        last(&d).1,
        "edit refused: there is no message at that position (PositionOutOfRange)"
    );
    send(&mut d, "/edit 0 nope");
    assert_eq!(
        last(&d).1,
        "edit refused: the message number must be a positive whole number (InvalidPosition)"
    );
    send(&mut d, "/edit 3");
    assert_eq!(
        last(&d).1,
        "usage: /edit <message number> <new text> (`/edit` alone lists the messages you can edit)"
    );

    send(&mut d, "/edit 3 better question");
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDim,
            "Rewound to your message 3; rerunning with the edited text.".into()
        )
    );
    assert!(d.state.is_generating());
    assert_eq!(d.kernel.inputs.last().unwrap(), "better question");
    assert!(d.kernel.calls.contains(&Call::Rewind(3)));
    assert_eq!(d.kernel.history.len(), 3);
    assert_eq!(d.kernel.history[2].blocks[0].text, "better question");
}

#[test]
fn compact_reports_the_kernel_result_in_the_zig_words() {
    let mut d = driver("");
    d.kernel.compact_report = Some(CompactReport {
        outcome: CompactOutcome::Compacted,
        before_tokens: 120_000,
        after_tokens: 8_200,
        ..Default::default()
    });
    send(&mut d, "/compact");
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Compacted the conversation: 120000 → 8200 context tokens.".into()
        )
    );
    let no_change = |messages, used| CompactReport {
        outcome: CompactOutcome::NoChange,
        before_tokens: used,
        after_tokens: used,
        messages,
        window_tokens: 200_000,
        threshold: 100_000,
    };
    for (report, text) in [
        (
            no_change(12, 36_200),
            "Nothing to compact: 12 messages use about 36.2K of 200.0K tokens, and /compact acts past 100.0K. Nearer the limit, metacodes compacts on its own and keeps a summary.",
        ),
        (
            no_change(2, 150_000),
            "Nothing to compact: 2 messages, too few to compact.",
        ),
        (no_change(0, 0), "Nothing to compact: 0 messages."),
        (
            no_change(5, 100_000),
            "Nothing to compact: 5 messages use about 100.0K of 200.0K tokens, and /compact acts past 100.0K. Nearer the limit, metacodes compacts on its own and keeps a summary.",
        ),
    ] {
        d.kernel.compact_report = Some(report);
        send(&mut d, "/compact");
        assert_eq!(last(&d), (CellKind::CommandResult, text.into()));
    }
    d.kernel.compact_report = Some(CompactReport {
        outcome: CompactOutcome::Degraded,
        ..Default::default()
    });
    send(&mut d, "/compact");
    assert_eq!(
        last(&d),
        (
            CellKind::ResultWarn,
            "Compaction fell back to dropping older messages; the summary could not be made."
                .into()
        )
    );
    d.kernel.compact_report = Some(CompactReport {
        outcome: CompactOutcome::Aborted,
        ..Default::default()
    });
    send(&mut d, "/compact");
    assert_eq!(last(&d).1, "Compaction was interrupted; nothing changed.");
    send(&mut d, "/compact now");
    assert_eq!(last(&d).1, "/compact takes no arguments");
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

#[test]
fn resume_loads_a_session_by_number_or_prefix() {
    let mut d = driver("");
    d.kernel.sessions_json = Some(
        r#"{"project_dir":"/p","sessions":[
            {"session_id":"aaaa00000000000000000001","title":"fix the build","model":"m1","last_modified_ns":2,"message_count":4},
            {"session_id":"bbbb00000000000000000002","title":"","model":"m2","last_modified_ns":1,"message_count":2}]}"#
            .into(),
    );
    d.kernel.saved_sessions.insert(
        "bbbb00000000000000000002".into(),
        vec![
            saved("user", "old question"),
            saved("assistant", "old answer"),
        ],
    );
    send(&mut d, "/resume zzz");
    assert_eq!(last(&d).1, "No session matching 'zzz'");

    send(&mut d, "/resume bbbb");
    assert!(
        d.kernel
            .calls
            .contains(&Call::Resume("bbbb00000000000000000002".into()))
    );
    let cells = d.state.transcript.cells();
    assert_eq!(cells[0].kind, CellKind::Banner);
    assert_eq!(cells[1].text, "old question");
    assert_eq!(cells[2].text, "old answer");
    assert_eq!(cells[3].text, "/resume bbbb");
    assert_eq!(
        last(&d).1,
        "Resumed session (2 messages). Continue by sending a message."
    );
    assert!(!screen(&d).contains("Resume a session"));

    send(&mut d, "/resume 9");
    assert_eq!(last(&d).1, "No session matching '9'");
    d.kernel.saved_sessions.clear();
    send(&mut d, "/resume 1");
    assert_eq!(
        last(&d).1,
        "load failed: InvalidArgument (session state unchanged)"
    );
}

const ONE_SAVED_SESSION: &str = r#"{"project_dir":"/p","sessions":[
    {"session_id":"aaaa00000000000000000001","title":"fix the build","model":"m1","last_modified_ns":2,"message_count":2}]}"#;

#[test]
fn a_refused_resume_leaves_the_conversation_on_screen_with_the_reason_under_it() {
    let mut d = driver("await-input\nassistant 记住了\nend\n");
    send(&mut d, "pineapple");
    d.advance(2);
    assert!(!d.state.is_generating());
    d.state.loop_remaining = Some(3);
    d.state.goal_status = Some("active".into());
    d.kernel.sessions_json = Some(ONE_SAVED_SESSION.into());
    let shown = |d: &Driver| -> Vec<(CellKind, String)> {
        d.state
            .transcript
            .cells()
            .iter()
            .map(|c| (c.kind, c.text.clone()))
            .collect()
    };
    let mut expected = shown(&d);
    send(&mut d, "/resume aaaa");

    assert!(
        d.kernel
            .calls
            .contains(&Call::Resume("aaaa00000000000000000001".into()))
    );
    expected.push((CellKind::User, "/resume aaaa".into()));
    expected.push((
        CellKind::CommandResult,
        "load failed: InvalidArgument (session state unchanged)".into(),
    ));
    assert_eq!(shown(&d), expected);
    assert_eq!(d.state.loop_remaining, Some(3));
    assert_eq!(d.state.goal_status.as_deref(), Some("active"));
    assert_eq!(d.kernel.history.len(), 2, "{:#?}", d.kernel.history);

    let rows = d.rows();
    let row = |needle: &str| {
        rows.iter()
            .position(|r| r.contains(needle))
            .unwrap_or_else(|| panic!("no row with {needle:?} in {rows:#?}"))
    };
    let asked = row("pineapple");
    let answered = row("记住了");
    let command = row("/resume aaaa");
    let reason = row("load failed: InvalidArgument (session state unchanged)");
    assert!(
        asked < answered && answered < command && command < reason,
        "{rows:#?}"
    );
}

#[test]
fn only_an_accepted_resume_erases_the_terminal() {
    use metacodes_tui::app::UiState;
    use metacodes_tui::app::run::Pending;
    use metacodes_tui::app::run::apply_all;
    use metacodes_tui::kernel::Kernel;
    use metacodes_tui::kernel::fake::FakeKernel;
    use metacodes_tui::kernel::fake::Pace;
    use metacodes_tui::kernel::fake::Script;

    for accepted in [false, true] {
        let mut kernel = FakeKernel::new(
            Script::parse("").unwrap(),
            Pace::Manual,
            std::sync::Arc::new(|_| {}),
        );
        kernel.sessions_json = Some(ONE_SAVED_SESSION.into());
        if accepted {
            kernel.saved_sessions.insert(
                "aaaa00000000000000000001".into(),
                vec![
                    saved("user", "old question"),
                    saved("assistant", "old answer"),
                ],
            );
        }
        let mut state = UiState::new(kernel.session_info(), 100, 30);
        state.push_banner();
        state.echo_user("pineapple");
        let mut pending = Pending::default();
        let fx = metacodes_tui::app::submit(&mut state, "/resume 1".into());
        apply_all(&mut state, fx, &mut kernel, &mut pending);
        assert_eq!(pending.clear, accepted, "accepted={accepted}");
        assert!(pending.dirty, "accepted={accepted}");
        let has = |text: &str| state.transcript.cells().iter().any(|c| c.text == text);
        assert_eq!(has("pineapple"), !accepted, "accepted={accepted}");
        assert_eq!(has("old question"), accepted, "accepted={accepted}");
    }
}

fn test_run_options() -> metacodes_tui::app::run::RunOptions {
    metacodes_tui::app::run::RunOptions {
        auto_interval: None,
        probe_kitty: false,
        debug_keys: false,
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

fn fake_goal(status: &str) -> serde_json::Value {
    serde_json::json!({
        "id": "0123456789abcdef01234567",
        "objective": "Ship #1299",
        "status": status,
        "token_budget": null,
        "tokens_used": 0,
        "time_used_ms": 0,
    })
}

#[test]
fn successful_resume_silently_refreshes_goal_status() {
    use metacodes_tui::kernel::GoalCall;

    let mut d = driver("");
    d.kernel.sessions_json = Some(
        r#"{"project_dir":"/p","sessions":[
            {"session_id":"aaaa00000000000000000001","title":"with goal","model":"m1","last_modified_ns":2,"message_count":2},
            {"session_id":"bbbb00000000000000000002","title":"no goal","model":"m1","last_modified_ns":1,"message_count":2}
        ]}"#
        .into(),
    );
    let msgs = vec![
        saved("user", "old question"),
        saved("assistant", "old answer"),
    ];
    d.kernel
        .saved_sessions
        .insert("aaaa00000000000000000001".into(), msgs.clone());
    d.kernel
        .saved_sessions
        .insert("bbbb00000000000000000002".into(), msgs);
    d.kernel
        .saved_goals
        .insert("aaaa00000000000000000001".into(), Some(fake_goal("active")));
    d.kernel
        .saved_goals
        .insert("bbbb00000000000000000002".into(), None);

    d.state.goal_status = Some("paused".into());
    send(&mut d, "/resume aaaa");

    let resume_pos = d
        .kernel
        .calls
        .iter()
        .position(|c| *c == Call::Resume("aaaa00000000000000000001".into()))
        .expect("Call::Resume");
    let goal_pos = d
        .kernel
        .calls
        .iter()
        .rposition(|c| *c == Call::Goal(GoalCall::Get))
        .expect("Call::Goal(GoalCall::Get)");
    assert!(goal_pos > resume_pos, "{:#?}", d.kernel.calls);
    assert_eq!(d.state.goal_status.as_deref(), Some("active"));
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Resumed session (2 messages). Continue by sending a message.".into()
        )
    );

    send(&mut d, "/resume bbbb");
    assert_eq!(d.state.goal_status, None);
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Resumed session (2 messages). Continue by sending a message.".into()
        )
    );

    d.kernel.refuse_goal = Some("Busy".into());
    send(&mut d, "/resume aaaa");
    assert_eq!(d.state.goal_status, None);
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Resumed session (2 messages). Continue by sending a message.".into()
        )
    );
    assert!(
        !d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.kind == CellKind::ResultDanger)
    );
}

#[test]
fn stale_goal_refresh_reply_after_clear_or_session_change_is_ignored() {
    use metacodes_tui::app::Effect;
    use metacodes_tui::app::UiState;
    use metacodes_tui::app::dispatch;
    use metacodes_tui::app::sessions;
    use metacodes_tui::kernel::GoalCall;
    use metacodes_tui::kernel::Kernel;
    use metacodes_tui::kernel::Reply;
    use metacodes_tui::kernel::fake::FakeKernel;
    use metacodes_tui::kernel::fake::Pace;
    use metacodes_tui::kernel::fake::Script;
    use std::time::Instant;

    let kernel = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Manual,
        std::sync::Arc::new(|_| {}),
    );
    let mut state = UiState::new(kernel.session_info(), 100, 30);
    let msgs = vec![saved("user", "q"), saved("assistant", "a")];
    let fx = sessions::resumed(&mut state, "/resume 1", &msgs);
    let stale_ask = fx
        .into_iter()
        .find_map(|e| match e {
            Effect::Kernel(ask) if ask.call() == Call::Goal(GoalCall::Get) => Some(ask),
            _ => None,
        })
        .expect("sessions::resumed must emit a GoalCall::Get ask");

    let cleared = dispatch(&mut state, Event::SessionCleared(Ok(())), Instant::now());
    assert!(!cleared.is_empty());
    let cells_after_clear = state.transcript.cells().len();

    let fx = dispatch(
        &mut state,
        Event::KernelReply {
            ask: stale_ask.clone(),
            result: Ok(Reply::Json(
                serde_json::json!({ "goal": fake_goal("active") }).to_string(),
            )),
        },
        Instant::now(),
    );
    assert!(fx.is_empty(), "{fx:?}");
    assert_eq!(state.goal_status, None);
    assert_eq!(state.transcript.cells().len(), cells_after_clear);

    let fx2 = sessions::resumed(&mut state, "/resume 2", &msgs);
    let current_ask = fx2
        .into_iter()
        .find_map(|e| match e {
            Effect::Kernel(ask) if ask.call() == Call::Goal(GoalCall::Get) => Some(ask),
            _ => None,
        })
        .expect("second sessions::resumed must emit a GoalCall::Get ask");
    assert_ne!(stale_ask, current_ask);
    let cells_after_resume2 = state.transcript.cells().len();

    let fx = dispatch(
        &mut state,
        Event::KernelReply {
            ask: stale_ask,
            result: Ok(Reply::Json(
                serde_json::json!({ "goal": fake_goal("paused") }).to_string(),
            )),
        },
        Instant::now(),
    );
    assert!(fx.is_empty(), "{fx:?}");
    assert_eq!(state.goal_status, None);
    assert_eq!(state.transcript.cells().len(), cells_after_resume2);

    let fx = dispatch(
        &mut state,
        Event::KernelReply {
            ask: current_ask.clone(),
            result: Err("Unsupported".into()),
        },
        Instant::now(),
    );
    assert!(fx.is_empty(), "{fx:?}");
    assert_eq!(state.goal_status, None);
    assert_eq!(state.transcript.cells().len(), cells_after_resume2);

    let fx = dispatch(
        &mut state,
        Event::KernelReply {
            ask: current_ask,
            result: Ok(Reply::Json(
                serde_json::json!({ "goal": fake_goal("active") }).to_string(),
            )),
        },
        Instant::now(),
    );
    assert!(fx.is_empty(), "{fx:?}");
    assert_eq!(state.goal_status.as_deref(), Some("active"));
    assert_eq!(state.transcript.cells().len(), cells_after_resume2);
}

#[test]
fn resumed_startup_silently_refreshes_goal_status() {
    use metacodes_tui::app::run::prepare_state;
    use metacodes_tui::app::startup::SuggestionGit;
    use metacodes_tui::kernel::GoalCall;
    use metacodes_tui::kernel::fake::FakeKernel;
    use metacodes_tui::kernel::fake::Pace;
    use metacodes_tui::kernel::fake::Script;

    let options = test_run_options();

    let mut with_messages = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Manual,
        std::sync::Arc::new(|_| {}),
    );
    with_messages.saved_messages = vec![saved("user", "hi"), saved("assistant", "hello")];
    with_messages.goal = Some(fake_goal("active"));
    let state = prepare_state(
        &mut with_messages,
        &options,
        100,
        30,
        &mut SuggestionGit::off(),
    );
    assert!(
        with_messages.calls.contains(&Call::Goal(GoalCall::Get)),
        "{:#?}",
        with_messages.calls
    );
    assert_eq!(state.goal_status.as_deref(), Some("active"));
    assert!(
        !state
            .transcript
            .cells()
            .iter()
            .any(|c| matches!(c.kind, CellKind::CommandResult | CellKind::ResultDanger))
    );

    let mut with_id_only = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Manual,
        std::sync::Arc::new(|_| {}),
    );
    with_id_only.resume_id = Some("0123456789abcdef01234567".into());
    with_id_only.goal = Some(fake_goal("paused"));
    let state = prepare_state(
        &mut with_id_only,
        &options,
        100,
        30,
        &mut SuggestionGit::off(),
    );
    assert!(with_id_only.calls.contains(&Call::Goal(GoalCall::Get)));
    assert_eq!(state.goal_status.as_deref(), Some("paused"));

    let mut failing = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Manual,
        std::sync::Arc::new(|_| {}),
    );
    failing.resume_id = Some("0123456789abcdef01234567".into());
    failing.refuse_goal = Some("Unsupported".into());
    let state = prepare_state(&mut failing, &options, 100, 30, &mut SuggestionGit::off());
    assert_eq!(state.goal_status, None);
    assert!(
        !state
            .transcript
            .cells()
            .iter()
            .any(|c| matches!(c.kind, CellKind::CommandResult | CellKind::ResultDanger))
    );

    let mut fresh = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Manual,
        std::sync::Arc::new(|_| {}),
    );
    fresh.goal = Some(fake_goal("active"));
    let state = prepare_state(&mut fresh, &options, 100, 30, &mut SuggestionGit::off());
    assert!(!fresh.calls.contains(&Call::Goal(GoalCall::Get)));
    assert_eq!(state.goal_status, None);
}

#[test]
fn goal_set_view_budget_actions_and_clear() {
    let mut d = driver("");
    send(&mut d, "/goal");
    assert_eq!(last(&d).1, "No goal set. Use /goal set <objective>.");
    send(&mut d, "/goal pause");
    assert_eq!(
        last(&d),
        (CellKind::ResultDanger, "/goal failed: no goal set".into())
    );
    send(&mut d, "/goal set ");
    assert!(last(&d).1.starts_with("usage: /goal"));
    send(&mut d, &format!("/goal set {}", "x".repeat(4001)));
    assert_eq!(
        last(&d).1,
        "/goal failed: objective is longer than 4000 characters"
    );
    send(&mut d, "/goal set Ship the importer");
    assert_eq!(
        last(&d).1,
        "Goal set.\nGoal [active]\n  id:      0123456789abcdef01234567\n  target:  Ship the importer\n  budget:  none (0 tokens used)"
    );
    send(&mut d, "/goal budget 2000");
    assert_eq!(
        last(&d).1,
        "Goal [active]\n  id:      0123456789abcdef01234567\n  target:  Ship the importer\n  budget:  2000 tokens (0 used, 2000 left)"
    );
    send(&mut d, "/goal edit Ship it twice");
    assert!(last(&d).1.starts_with("Goal updated.\nGoal [active]"));
    assert!(last(&d).1.contains("  target:  Ship it twice"));
    send(&mut d, "/goal pause");
    assert!(last(&d).1.starts_with("Goal [paused]"));
    send(&mut d, "/goal resume");
    assert!(last(&d).1.starts_with("Goal [active]"));
    send(&mut d, "/goal complete");
    assert!(last(&d).1.starts_with("Goal [complete]"));
    send(&mut d, "/goal blocked");
    assert_eq!(
        last(&d).1,
        "/goal failed: the goal is complete; /goal resume reopens it"
    );
    send(&mut d, "/goal budget none");
    assert!(last(&d).1.ends_with("  budget:  none (0 tokens used)"));
    send(&mut d, "/goal budget lots");
    assert_eq!(
        last(&d).1,
        "usage: /goal [view|set <objective>|edit <objective>|budget <tokens|none>|pause|resume|run [n]|stop|complete|blocked|clear]"
    );
    send(&mut d, "/goal help");
    assert!(
        last(&d)
            .1
            .starts_with("Goal commands:\n  /goal                         Show current goal")
    );
    send(&mut d, "/goal clear");
    assert_eq!(last(&d).1, "Goal cleared.");
    send(&mut d, "/goal status");
    assert_eq!(last(&d).1, "No goal set. Use /goal set <objective>.");
}

#[test]
fn goal_run_keeps_working_until_the_limit() {
    let mut d = driver(
        "assistant step\nend\nawait-input\nassistant step\nend\nawait-input\nassistant step\nend\n",
    );
    send(&mut d, "/goal run");
    assert_eq!(last(&d).1, "Set a goal first: /goal set <objective>");
    send(&mut d, "/goal set Ship");
    send(&mut d, "/goal pause");
    send(&mut d, "/goal run 2");
    assert_eq!(
        last(&d).1,
        "Goal must be active before loop continuation can start."
    );
    send(&mut d, "/goal resume");
    send(&mut d, "/goal run 0");
    assert!(last(&d).1.starts_with("usage: /goal"));
    send(&mut d, "/goal run 2");
    assert!(d.state.is_generating());
    let texts: Vec<String> = d
        .state
        .transcript
        .cells()
        .iter()
        .map(|c| c.text.clone())
        .collect();
    assert!(
        texts.contains(&"Loop continuation: on (2 remaining)\nGoal status: active".to_string()),
        "{texts:#?}"
    );
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDim,
            "[loop continuation: 1 remaining]".into()
        )
    );
    d.advance(2);
    assert!(d.state.is_generating());
    assert_eq!(last(&d).1, "[loop continuation: 0 remaining]");
    d.advance(3);
    assert!(!d.state.is_generating());
    assert_eq!(last(&d).1, "[loop continuation stopped: limit reached]");
    assert_eq!(
        d.kernel
            .calls
            .iter()
            .filter(|c| **c == Call::GoalContinue)
            .count(),
        2
    );
    assert_eq!(d.state.loop_remaining, None);
}

#[test]
fn goal_stop_ends_the_loop() {
    let mut d = driver("");
    d.state.loop_remaining = Some(4);
    send(&mut d, "/goal stop");
    assert_eq!(last(&d).1, "Loop continuation stopped.");
    assert_eq!(d.state.loop_remaining, None);
}

#[test]
fn permissions_lists_the_mode_and_settings_layers() {
    let dir = tempfile::tempdir().unwrap();
    let project = dir.path().join("p");
    std::fs::create_dir_all(project.join(".git")).unwrap();
    std::fs::create_dir_all(project.join(".claude")).unwrap();
    std::fs::write(
        project.join(".claude/settings.local.json"),
        r#"{"permissions":{"allow":["Bash(git status)"],"deny":["Read(.env)"],"additionalDirectories":["../shared"],"disableAutoMode":true}}"#,
    )
    .unwrap();
    let mut d = Driver::new("", 80, 24, &project);
    d.state.permission_places = metacodes_tui::app::settings::PermissionPlaces::discover(
        &project,
        Some(dir.path().join("home")),
    );
    send(&mut d, "/permissions");
    assert_eq!(
        last(&d).1,
        "Permission mode: default · Shift+Tab to cycle\nRules: none · add permissions.allow/ask/deny to .claude/settings.json\nSettings layers (1):\n  [local_project] allow=1 ask=0 deny=1\n      allow: Bash(git status)\n      deny:  Read(.env)\n      +dir:  ../shared\n  disableAutoMode: true"
    );
}

#[test]
fn permissions_shows_canonical_mode_and_session_rules() {
    let mut d = driver("");
    d.state.info.permission_mode = "accept_edits".into();
    d.state.session_rules.allow.push("Bash(git status)".into());
    d.state.session_rules.deny.push("Write(.env)".into());
    send(&mut d, "/permissions");
    assert_eq!(
        last(&d).1,
        "Permission mode: accept edits · Shift+Tab to cycle\nRules: none · add permissions.allow/ask/deny to .claude/settings.json\nSession rules (2):\n  allow: Bash(git status)\n  deny:  Write(.env)"
    );
    d.state.info.permission_mode = "full_access".into();
    d.state.session_rules.allow.clear();
    d.state.session_rules.deny.clear();
    send(&mut d, "/permissions");
    assert!(
        last(&d)
            .1
            .starts_with("Permission mode: full access · Shift+Tab to cycle\n"),
        "{}",
        last(&d).1
    );
}

#[test]
fn cost_uses_configured_prices_before_the_builtin_table() {
    use metacodes_tui::app::model_picker::Offer;
    use metacodes_tui::app::model_picker::OfferPrice;
    use metacodes_tui::app::pricing;
    let prices = pricing::parse_configured(
        r#"{"model_prices":{"fake-model":{"input":2,"output":10},"x/other":{"input":1,"output":1,"cached_input":0.5,"cache_write":0.25}}}"#,
    )
    .unwrap();
    assert_eq!(prices.len(), 2);
    assert_eq!(prices[0].rates.cache_read_per_mtok, 2.0);
    assert!(pricing::parse_configured(r#"{"model_prices":{"m":{"input":1}}}"#).is_none());
    assert!(
        pricing::parse_configured(r#"{"model_prices":{"m":{"input":1,"output":1,"x":1}}}"#)
            .is_none()
    );
    assert!(pricing::parse_configured(r#"{}"#).unwrap().is_empty());
    assert_eq!(
        pricing::rate_for("claude-opus-4").unwrap().input_per_mtok,
        15.0
    );
    assert_eq!(
        pricing::rate_for("claude-3-haiku").unwrap().output_per_mtok,
        5.0
    );
    assert_eq!(
        pricing::rate_for("claude-sonnet-4").unwrap().input_per_mtok,
        3.0
    );
    assert_eq!(
        pricing::rate_for("meta-llama/llama-3:free")
            .unwrap()
            .input_per_mtok,
        0.0
    );
    for unknown in [
        "gpt-4o",
        "gemini-2.5-pro",
        "deepseek-chat",
        "kimi-k2.5",
        "glm-5.2",
        "fake-model",
    ] {
        assert_eq!(pricing::rate_for(unknown), None, "{unknown}");
    }
    assert_eq!(
        pricing::effective_rates(&prices, "anthropic/fake-model")
            .unwrap()
            .input_per_mtok,
        2.0
    );

    let mut d = driver("user q\nusage 1000000 100000\nend\n");
    d.state.model_prices = prices;
    d.advance(3);
    send(&mut d, "/cost");
    assert_eq!(
        last(&d).1,
        "Total cost:  $3.0000\nUsage:       1000000 input, 100000 output, 0 cache read, 0 cache write\nModel:       fake-model"
    );

    d.state.model_prices.clear();
    d.state.info.model = "deepseek-chat".into();
    send(&mut d, "/cost");
    assert_eq!(
        last(&d).1,
        "Total cost:  unknown (no rate configured; set model_prices in config.json)\nUsage:       1000000 input, 100000 output, 0 cache read, 0 cache write\nModel:       deepseek-chat"
    );

    d.state.current_offer = Some(Offer {
        model: "deepseek-chat".into(),
        price: Some(OfferPrice {
            input_micros: 500_000,
            output_micros: 2_000_000,
            cached_input_micros: Some(100_000),
            cache_write_micros: None,
        }),
        ..Default::default()
    });
    send(&mut d, "/cost");
    assert_eq!(
        last(&d).1,
        "Total cost:  $0.7000\nUsage:       1000000 input, 100000 output, 0 cache read, 0 cache write\nModel:       deepseek-chat"
    );

    d.state.current_offer = None;
    d.state.info.model = "openrouter/model:free".into();
    send(&mut d, "/cost");
    assert_eq!(
        last(&d).1,
        "Total cost:  $0.0000\nUsage:       1000000 input, 100000 output, 0 cache read, 0 cache write\nModel:       openrouter/model:free"
    );
}

#[test]
fn clear_and_resume_reset_usage_tasks_and_agents() {
    use metacodes_tui::app::AgentJob;
    use metacodes_tui::app::TaskRow;
    use metacodes_tui::kernel::event::TaskEntry;

    let mut d = driver("user q\nusage 500000 100000\nend\n");
    d.state.info.model = "claude-sonnet-4".into();
    d.advance(3);
    d.state.tasks.push(TaskRow {
        entry: TaskEntry {
            id: "t1".into(),
            subject: "task".into(),
            active_form: None,
            status: "in_progress".into(),
            claim_seq: 0,
        },
        done_at: None,
    });
    d.state.agents.push(AgentJob {
        id: "a1".into(),
        agent_type: "Explore".into(),
        desc: "scan".into(),
        state: "running".into(),
        tool_calls: 1,
        tokens: 10,
        started: d.state.clock,
        ended: None,
    });
    send(&mut d, "/clear");
    assert_eq!(
        d.state.usage,
        metacodes_tui::kernel::event::Usage::default()
    );
    assert!(d.state.tasks.is_empty());
    assert!(d.state.agents.is_empty());
    send(&mut d, "/cost");
    assert_eq!(
        last(&d).1,
        "Total cost:  $0.0000\nUsage:       0 input, 0 output, 0 cache read, 0 cache write\nModel:       claude-sonnet-4"
    );

    let mut d = driver("user q\nusage 500000 100000\nend\n");
    d.state.info.model = "claude-sonnet-4".into();
    d.advance(3);
    d.state.tasks.push(TaskRow {
        entry: TaskEntry {
            id: "t2".into(),
            subject: "task".into(),
            active_form: None,
            status: "pending".into(),
            claim_seq: 0,
        },
        done_at: None,
    });
    d.state.agents.push(AgentJob {
        id: "a2".into(),
        agent_type: "Explore".into(),
        desc: "scan".into(),
        state: "running".into(),
        tool_calls: 1,
        tokens: 10,
        started: d.state.clock,
        ended: None,
    });
    d.kernel.sessions_json =
        Some(r#"{"project_dir":"/p","sessions":[{"session_id":"s-1","title":"earlier"}]}"#.into());
    d.kernel.saved_sessions.insert("s-1".into(), Vec::new());
    send(&mut d, "/resume 1");
    assert_eq!(
        d.state.usage,
        metacodes_tui::kernel::event::Usage::default()
    );
    assert!(d.state.tasks.is_empty());
    assert!(d.state.agents.is_empty());
    send(&mut d, "/cost");
    assert_eq!(
        last(&d).1,
        "Total cost:  $0.0000\nUsage:       0 input, 0 output, 0 cache read, 0 cache write\nModel:       claude-sonnet-4"
    );
}

#[test]
fn a_slash_inside_a_sentence_goes_to_the_model_and_blank_input_does_nothing() {
    let mut d = driver("");
    send(&mut d, "   ");
    assert!(d.kernel.inputs.is_empty());
    let mut d = driver("");
    send(&mut d, "what is 1/2?");
    assert_eq!(d.kernel.inputs, vec!["what is 1/2?".to_string()]);
}

#[test]
fn pane_rows_draw_the_rule_options_search_and_footer() {
    use metacodes_tui::view::pane::Pane;
    let mut p = Pane::new(30);
    p.rule();
    p.option(Some(1), true, "Yes", "allow once");
    p.option(Some(2), false, "No", "");
    p.search("", "Search models…");
    p.search("son", "Search models…");
    p.footer("Esc to cancel");
    let rows: Vec<String> = p
        .lines
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect();
    assert_eq!(rows[0], "▔".repeat(30));
    assert_eq!(rows[1], "  ❯ 1. Yes · allow once");
    assert_eq!(rows[2], "    2. No");
    assert_eq!(rows[3], "  ⌕ Search models…");
    assert_eq!(rows[4], "  ⌕ son");
    assert_eq!(rows[5], "  Esc to cancel");
}

#[test]
fn goal_title_is_bold() {
    use ratatui::style::Modifier;
    let mut d = driver("");
    send(&mut d, "/goal set Ship");
    let cell = d.state.transcript.cells().last().unwrap();
    assert_eq!(cell.kind, CellKind::Lines);
    let title = &cell.lines[1];
    assert_eq!(title.spans[0].content, "Goal");
    assert!(title.spans[0].style.add_modifier.contains(Modifier::BOLD));
    assert_eq!(title.spans[1].content, " [active]");
    assert!(screen(&d).contains("     Goal [active]"), "{}", screen(&d));
}

#[test]
fn goal_budget_reached_ends_the_loop() {
    let mut d = driver(
        "assistant step\nevent {\"goal_updated\":{\"id\":\"0123456789abcdef01234567\",\"objective\":\"Ship\",\"status\":\"budget_limited\",\"token_budget\":100,\"tokens_used\":120}}\nend\nawait-input\nassistant never\nend\n",
    );
    send(&mut d, "/goal set Ship");
    send(&mut d, "/goal run 3");
    assert!(d.state.is_generating());
    d.advance(3);
    assert!(!d.state.is_generating());
    assert_eq!(
        last(&d),
        (CellKind::ResultDim, "[goal budget reached]".into())
    );
    assert_eq!(d.state.loop_remaining, None);
    assert_eq!(d.kernel.inputs.len(), 1, "{:?}", d.kernel.inputs);
}

#[test]
fn permissions_lists_config_json_rules_and_the_user_layer() {
    let dir = tempfile::tempdir().unwrap();
    let project = dir.path().join("p");
    let home = dir.path().join("home");
    let state = dir.path().join("state");
    std::fs::create_dir_all(project.join(".git")).unwrap();
    std::fs::create_dir_all(home.join(".claude")).unwrap();
    std::fs::create_dir_all(&state).unwrap();
    std::fs::write(
        home.join(".claude/settings.json"),
        r#"{"permissions":{"ask":["WebFetch"],"additionalDirectories":["~/notes"],"disableBypassPermissionsMode":true}}"#,
    )
    .unwrap();
    std::fs::write(
        state.join("config.json"),
        r#"{"permission_rules":[{"match":{"tool":"Bash","command_prefix":"git "},"decision":"allow"},{"match":{"tool":"Edit","path_glob":"src/**"},"decision":"ask"},{"match":{"tool":"Read"},"decision":"maybe"},{"decision":"deny"}]}"#,
    )
    .unwrap();
    let mut d = Driver::new("", 80, 24, &project);
    d.state.state_root = Some(state.clone());
    d.state.permission_places =
        metacodes_tui::app::settings::PermissionPlaces::discover(&project, Some(home));
    send(&mut d, "/permissions");
    assert_eq!(
        last(&d).1,
        "Permission mode: default · Shift+Tab to cycle\nRules (2):\n  [allow] tool=Bash command_prefix=\"git \"\n  [ask] tool=Edit path_glob=\"src/**\"\nSettings layers (1):\n  [user] allow=0 ask=1 deny=0\n      ask:   WebFetch\n      +dir:  ~/notes\n  disableBypassPermissionsMode: true"
    );
    std::fs::write(state.join("config.json"), r#"{"permission_rules":[]}"#).unwrap();
    send(&mut d, "/permissions");
    assert!(
        last(&d).1.contains("\nRules: none\nSettings layers (1):"),
        "{}",
        last(&d).1
    );
}

#[test]
fn the_wheel_scrolls_the_open_viewer_and_leaves_the_transcript_where_it_was() {
    use crossterm::event::MouseEvent;
    use crossterm::event::MouseEventKind;
    let wheel = |kind| {
        Event::Mouse(MouseEvent {
            kind,
            column: 10,
            row: 5,
            modifiers: KeyModifiers::NONE,
        })
    };
    let mut d = driver("");
    d.state.mouse = true;
    for i in 0..60 {
        d.state
            .transcript
            .push(CellKind::Notice, &format!("line {i}"));
        let mut q = saved("user", &format!("q{i}"));
        q.index = 2 * i;
        let mut a = saved("assistant", &format!("a{i}"));
        a.index = 2 * i + 1;
        d.kernel.history.push(q);
        d.kernel.history.push(a);
    }
    d.state.transcript.scroll_to_bottom();
    let body = d.state.transcript_height();
    d.event(wheel(MouseEventKind::ScrollUp));
    d.event(wheel(MouseEventKind::ScrollUp));
    let anchored = d.state.transcript.top_index(80, body);
    let now = d.state.clock;
    let fx = metacodes_tui::app::open_viewer(&mut d.state, now);
    d.apply_effects(fx);
    assert!(d.state.viewer.is_some());
    assert_eq!(d.state.transcript.top_index(80, body), anchored);
    let max = d.state.viewer.as_ref().expect("viewer").max_top(80, 24);
    for _ in 0..3 {
        d.event(wheel(MouseEventKind::ScrollUp));
    }
    assert_eq!(d.state.viewer.as_ref().unwrap().top(80, 24), max - 3);
    d.event(wheel(MouseEventKind::ScrollDown));
    assert_eq!(d.state.viewer.as_ref().unwrap().top(80, 24), max - 2);
    assert_eq!(d.state.transcript.top_index(80, body), anchored);
    d.event(key(KeyCode::Esc));
    assert!(d.state.viewer.is_none());
    assert_eq!(d.state.transcript.top_index(80, body), anchored);
    d.event(wheel(MouseEventKind::ScrollUp));
    assert_eq!(d.state.transcript.top_index(80, body), anchored - 1);
}

#[test]
fn a_slash_command_followed_by_a_newline_parses_its_verb_instead_of_sending_a_prompt() {
    use metacodes_tui::app::feedback;
    let mut d = driver("");
    d.event(Event::Paste("/status".into()));
    d.event(ctrl('j'));
    d.event(Event::Paste("extra".into()));
    d.event(key(KeyCode::Enter));
    assert_eq!(last(&d).1, "/status takes no arguments");
    assert!(d.kernel.inputs.is_empty(), "{:?}", d.kernel.inputs);

    d.event(Event::Paste("/bug".into()));
    d.event(ctrl('j'));
    d.event(Event::Paste("details".into()));
    d.event(key(KeyCode::Enter));
    assert!(d.kernel.inputs.is_empty(), "{:?}", d.kernel.inputs);
    assert_eq!(
        d.state
            .feedback
            .flow
            .as_ref()
            .map(|f| f.description.as_str()),
        Some("details")
    );
    assert_eq!(last(&d).1, feedback::ASK_ATTACH);
    send(&mut d, "/cancel");
    assert!(!feedback::active(&d.state));

    send(&mut d, "/help\r\nme");
    assert_eq!(last(&d).1, "/help takes no arguments");
    assert!(d.state.help_dialog.is_none());
    assert!(d.kernel.inputs.is_empty(), "{:?}", d.kernel.inputs);
}

#[test]
fn cost_without_active_model_names_not_set_and_unknown_rate() {
    let mut d = driver("");
    d.state.set_unbound(Some("No model is set up.".into()));
    send(&mut d, "/cost");
    assert_eq!(
        last(&d).1,
        "Total cost:  unknown (no rate configured; set model_prices in config.json)\nUsage:       0 input, 0 output, 0 cache read, 0 cache write\nModel:       not set"
    );
    assert!(d.kernel.inputs.is_empty(), "{:?}", d.kernel.inputs);
}

fn resumed_conversation() -> Vec<SavedMessage> {
    let shell = format!(
        "[shell] $ echo SHELL_IN_SESSION\n{}",
        r#"{"schema_version":"metacodes.bash-result.v2","stdout":"SHELL_IN_SESSION\n","stderr":"","exit_code":0}"#
    );
    vec![
        saved("user", "explain demo"),
        saved("user", &shell),
        SavedMessage {
            role: "assistant".into(),
            origin: "participant".into(),
            blocks: vec![
                SavedBlock {
                    kind: "thinking".into(),
                    thinking: "weighing the demo".into(),
                    ..Default::default()
                },
                SavedBlock {
                    kind: "text".into(),
                    text: "Final **answer** here.".into(),
                    ..Default::default()
                },
            ],
            ..Default::default()
        },
    ]
}

fn kinds_and_texts(cells: &[metacodes_tui::transcript::Cell]) -> Vec<(CellKind, String)> {
    cells.iter().map(|c| (c.kind, c.text.clone())).collect()
}

#[test]
fn startup_resume_replays_shell_records_and_thinking_after_the_setup_notice() {
    use metacodes_tui::app::run::RunOptions;
    use metacodes_tui::app::run::prepare_state;
    use metacodes_tui::app::settings::CliPermissions;
    use metacodes_tui::app::startup::SuggestionGit;
    use metacodes_tui::kernel::fake::FakeKernel;
    use metacodes_tui::kernel::fake::Pace;
    use metacodes_tui::kernel::fake::Script;

    let mut kernel = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Manual,
        std::sync::Arc::new(|_| {}),
    );
    kernel.saved_messages = resumed_conversation();
    kernel.resume_id = Some("aaaa00000000000000000001".into());
    kernel.first_start = true;
    let options = RunOptions {
        auto_interval: None,
        probe_kitty: false,
        debug_keys: false,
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
    let state = prepare_state(&mut kernel, &options, 100, 30, &mut SuggestionGit::off());
    let cells = kinds_and_texts(state.transcript.cells());
    let setup = cells
        .iter()
        .position(|(_, text)| text.starts_with("To start: /login"))
        .expect("the setup notice");
    let first_prompt = cells
        .iter()
        .position(|(kind, _)| *kind == CellKind::User)
        .expect("a replayed prompt");
    assert!(setup < first_prompt, "{cells:#?}");
    assert_eq!(
        cells[first_prompt..].to_vec(),
        vec![
            (CellKind::User, "explain demo".to_string()),
            (CellKind::User, "!echo SHELL_IN_SESSION".to_string()),
            (CellKind::CommandResult, "SHELL_IN_SESSION".to_string()),
            (CellKind::Thinking, "✻ Thought".to_string()),
            (CellKind::Assistant, "Final **answer** here.".to_string()),
            (
                CellKind::Notice,
                "Resumed session (3 messages). Continue by sending a message.".to_string()
            ),
        ]
    );
    let rows = state.transcript.plain_lines(100).join("\n");
    assert!(rows.contains("❯ !echo SHELL_IN_SESSION"), "{rows}");
    assert!(rows.contains("⎿  SHELL_IN_SESSION"), "{rows}");
    assert!(rows.contains("✻ Thought"), "{rows}");
    assert!(!rows.contains("bash-result"), "{rows}");
    assert!(!rows.contains("[shell]"), "{rows}");
    assert!(!rows.contains("weighing the demo"), "{rows}");
}

#[test]
fn slash_resume_replays_shell_records_and_thinking_then_reports_the_count() {
    let mut d = driver("");
    d.kernel.sessions_json = Some(
        r#"{"project_dir":"/p","sessions":[
            {"session_id":"aaaa00000000000000000001","title":"demo","model":"m1","last_modified_ns":2,"message_count":3}]}"#
            .into(),
    );
    d.kernel
        .saved_sessions
        .insert("aaaa00000000000000000001".into(), resumed_conversation());
    send(&mut d, "/resume aaaa00000000000000000001");
    let cells = kinds_and_texts(d.state.transcript.cells());
    let first_prompt = cells
        .iter()
        .position(|(kind, _)| *kind == CellKind::User)
        .expect("a replayed prompt");
    assert_eq!(
        cells[first_prompt..].to_vec(),
        vec![
            (CellKind::User, "explain demo".to_string()),
            (CellKind::User, "!echo SHELL_IN_SESSION".to_string()),
            (CellKind::CommandResult, "SHELL_IN_SESSION".to_string()),
            (CellKind::Thinking, "✻ Thought".to_string()),
            (CellKind::Assistant, "Final **answer** here.".to_string()),
            (
                CellKind::User,
                "/resume aaaa00000000000000000001".to_string()
            ),
            (
                CellKind::CommandResult,
                "Resumed session (3 messages). Continue by sending a message.".to_string()
            ),
        ]
    );
}

fn printable(text: &str) -> bool {
    !text
        .chars()
        .any(|c| (c < ' ' && c != '\n' && c != '\t') || ('\u{7f}'..'\u{a0}').contains(&c))
}

#[test]
fn replayed_shell_output_has_its_control_sequences_replaced() {
    let stdout = "\u{1b}[31mred\u{1b}[0m\r\nline\u{1b}]52;c;aGk=\u{7}\r\u{9b}2J\n";
    let result = serde_json::json!({
        "schema_version": "metacodes.bash-result.v2",
        "stdout": stdout,
        "stderr": "warn\u{1b}[2K\n",
        "exit_code": 3,
    });
    let mut d = driver("");
    d.kernel.sessions_json = Some(
        r#"{"project_dir":"/p","sessions":[
            {"session_id":"aaaa00000000000000000001","title":"demo","model":"m1","last_modified_ns":2,"message_count":1}]}"#
            .into(),
    );
    d.kernel.saved_sessions.insert(
        "aaaa00000000000000000001".into(),
        vec![saved(
            "user",
            &format!("[shell] $ printf '\u{1b}]52;c;aGk=\u{7}'\n{result}"),
        )],
    );
    send(&mut d, "/resume aaaa00000000000000000001");
    let cells = kinds_and_texts(d.state.transcript.cells());
    let first = cells
        .iter()
        .position(|(kind, _)| *kind == CellKind::User)
        .expect("the replayed shell echo");
    assert_eq!(
        cells[first..first + 2].to_vec(),
        vec![
            (CellKind::User, "!printf '\u{fffd}]52;c;aGk=\u{fffd}'".to_string()),
            (
                CellKind::CommandResult,
                "\u{fffd}[31mred\u{fffd}[0m\nline\u{fffd}]52;c;aGk=\u{fffd}\u{fffd}\u{fffd}2J\nwarn\u{fffd}[2K"
                    .to_string()
            ),
        ]
    );
    for (_, text) in &cells {
        assert!(printable(text), "{text:?}");
    }
}

#[test]
fn live_shell_output_has_its_control_sequences_replaced() {
    let mut d = driver("");
    let inner = serde_json::json!({
        "stdout": "ok\u{1b}]52;c;aGk=\u{7}\r\nnext\u{1b}[1A",
        "stderr": "",
        "exit_code": 0,
    })
    .to_string();
    d.event(Event::ShellDone(Ok(
        serde_json::json!({"result": inner}).to_string()
    )));
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "ok\u{fffd}]52;c;aGk=\u{fffd}\nnext\u{fffd}[1A".to_string()
        )
    );
}

#[test]
fn a_user_message_that_starts_like_a_shell_record_replays_as_typed() {
    let mut d = driver("");
    d.kernel.sessions_json = Some(
        r#"{"project_dir":"/p","sessions":[
            {"session_id":"aaaa00000000000000000001","title":"demo","model":"m1","last_modified_ns":2,"message_count":3}]}"#
            .into(),
    );
    let typed = [
        "[shell] $ ls\nwhat does this print?",
        "[shell] $ ls\n[1, 2]",
        "[shell] $ ls\n{\"note\": \"not a shell result\"}",
    ];
    d.kernel.saved_sessions.insert(
        "aaaa00000000000000000001".into(),
        typed.iter().map(|t| saved("user", t)).collect(),
    );
    send(&mut d, "/resume aaaa00000000000000000001");
    let users: Vec<String> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::User)
        .map(|c| c.text.clone())
        .collect();
    let mut expected: Vec<String> = typed.iter().map(|t| t.to_string()).collect();
    expected.push("/resume aaaa00000000000000000001".into());
    assert_eq!(users, expected);
    assert!(
        !d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.text == "(No output)")
    );
}

#[test]
fn a_resumed_session_with_no_messages_reports_zero() {
    use metacodes_tui::app::run::RunOptions;
    use metacodes_tui::app::run::prepare_state;
    use metacodes_tui::app::settings::CliPermissions;
    use metacodes_tui::app::startup::SuggestionGit;
    use metacodes_tui::kernel::fake::FakeKernel;
    use metacodes_tui::kernel::fake::Pace;
    use metacodes_tui::kernel::fake::Script;

    let mut kernel = FakeKernel::new(
        Script::parse("").unwrap(),
        Pace::Manual,
        std::sync::Arc::new(|_| {}),
    );
    kernel.resume_id = Some("aaaa00000000000000000001".into());
    let options = RunOptions {
        auto_interval: None,
        probe_kitty: false,
        debug_keys: false,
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
    let state = prepare_state(&mut kernel, &options, 100, 30, &mut SuggestionGit::off());
    let cells = state.transcript.cells();
    assert!(!cells.iter().any(|c| c.kind == CellKind::User));
    let last = cells.last().expect("the summary");
    assert_eq!(
        (last.kind, last.text.as_str()),
        (
            CellKind::Notice,
            "Resumed session (0 messages). Continue by sending a message."
        )
    );
}

#[test]
fn interrupted_and_backgrounded_shell_records_replay_as_shell_runs() {
    let interrupted = r#"{"interrupted":true}"#;
    let backgrounded = serde_json::json!({
        "auto_backgrounded": true,
        "job_id": "bash_7",
        "partial_stdout": "building\u{1b}[1m\r\nstep 1\n",
        "partial_stderr": "warn\u{7}\n",
        "note": "Command exceeded 15s; moved to background.",
    })
    .to_string();
    let mut d = driver("");
    d.kernel.sessions_json = Some(
        r#"{"project_dir":"/p","sessions":[
            {"session_id":"aaaa00000000000000000001","title":"demo","model":"m1","last_modified_ns":2,"message_count":2}]}"#
            .into(),
    );
    d.kernel.saved_sessions.insert(
        "aaaa00000000000000000001".into(),
        vec![
            saved("user", &format!("[shell] $ sleep 100\n{interrupted}")),
            saved("user", &format!("[shell] $ make\n{backgrounded}")),
        ],
    );
    send(&mut d, "/resume aaaa00000000000000000001");
    let cells = kinds_and_texts(d.state.transcript.cells());
    let first = cells
        .iter()
        .position(|(kind, _)| *kind == CellKind::User)
        .expect("the replayed shell echo");
    assert_eq!(
        cells[first..first + 4].to_vec(),
        vec![
            (CellKind::User, "!sleep 100".to_string()),
            (CellKind::CommandResult, "Interrupted".to_string()),
            (CellKind::User, "!make".to_string()),
            (
                CellKind::CommandResult,
                "building\u{fffd}[1m\nstep 1\nwarn\u{fffd}\nStill running in the background as bash_7."
                    .to_string()
            ),
        ]
    );
}

#[test]
fn a_live_shell_run_that_was_interrupted_or_backgrounded_says_so() {
    let mut d = driver("");
    d.event(Event::ShellDone(Ok(
        serde_json::json!({"result": r#"{"interrupted":true}"#}).to_string(),
    )));
    assert_eq!(
        last(&d),
        (CellKind::CommandResult, "Interrupted".to_string())
    );
    let inner = serde_json::json!({
        "auto_backgrounded": true,
        "job_id": "bash_8",
        "partial_stdout": "",
        "partial_stderr": "",
    })
    .to_string();
    d.event(Event::ShellDone(Ok(
        serde_json::json!({"result": inner}).to_string()
    )));
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Still running in the background as bash_8.".to_string()
        )
    );
}

#[test]
fn a_live_shell_echo_has_its_control_characters_replaced() {
    let mut d = driver("");
    d.event(Event::Paste("!echo \u{1b}]52;c;aGk=\u{7}".into()));
    d.event(key(KeyCode::Enter));
    let echo = d
        .state
        .transcript
        .cells()
        .iter()
        .rev()
        .find(|c| c.kind == CellKind::User)
        .map(|c| c.text.clone());
    assert_eq!(echo.as_deref(), Some("!echo \u{fffd}]52;c;aGk=\u{fffd}"));
}

#[test]
fn a_backgrounded_shell_run_without_a_job_id_says_it_is_still_running() {
    let mut d = driver("");
    for inner in [
        serde_json::json!({"auto_backgrounded": true, "partial_stdout": "half\n"}),
        serde_json::json!({"auto_backgrounded": true, "job_id": ""}),
    ] {
        d.event(Event::ShellDone(Ok(
            serde_json::json!({"result": inner.to_string()}).to_string(),
        )));
        let expected = if inner.get("partial_stdout").is_some() {
            "half\nStill running in the background."
        } else {
            "Still running in the background."
        };
        assert_eq!(last(&d), (CellKind::CommandResult, expected.to_string()));
    }
}

#[test]
fn a_saved_skill_call_reads_as_the_typed_line_and_hides_its_body() {
    use metacodes_tui::kernel::event::show_skill_calls;
    let record = r#"{"type":"metask.skill-invocation/v1","catalog_revision":"ab","skill_id":"s1","invocation_name":"alpha-skill","arguments":{"values":["one","two words","","a\"b","\u001b[2Jx"]}}"#;
    let odd_name = r#"{"type":"metask.skill-invocation/v1","invocation_name":"x\u001b]0;T\u0007"}"#;
    let mut messages = vec![
        saved("user", record),
        saved("user", "# Skill: alpha-skill\nALPHA-BODY"),
        saved("assistant", "SKILL-DONE"),
        saved("user", "is metask.skill-invocation/v1 a record?"),
        saved("assistant", "no"),
        saved("user", odd_name),
    ];
    for (i, m) in messages.iter_mut().enumerate() {
        m.index = i;
    }
    show_skill_calls(&mut messages);
    let line = format!(
        r#"/alpha-skill one "two words" "" "a\"b" {}"#,
        metacodes_tui::transcript::tool_card::printable_text("\u{1b}[2Jx")
    );
    assert_eq!(messages[0].blocks[0].text, line);
    assert!(!line.contains('\x1b'));
    assert!(messages[1].blocks[0].host_injected);
    assert!(!messages[3].blocks[0].host_injected);
    assert_eq!(
        messages[3].blocks[0].text,
        "is metask.skill-invocation/v1 a record?"
    );
    assert!(!messages[5].blocks[0].text.contains('\x1b'));
    assert!(messages[5].blocks[0].text.starts_with("/x"));

    let listed = metacodes_tui::app::calls::editable_messages(&messages);
    assert!(listed.contains(&format!("     1  {line}")), "{listed}");
    assert!(!listed.contains("ALPHA-BODY"), "{listed}");
    assert!(!listed.contains("     2  "), "{listed}");
    assert!(listed.contains("     4  is metask"), "{listed}");

    let mut d = driver("");
    metacodes_tui::app::replay(&mut d.state, &messages);
    let users: Vec<String> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::User)
        .map(|c| c.text.clone())
        .collect();
    assert_eq!(users.len(), 3, "{users:#?}");
    assert_eq!(users[0], line);
    assert!(
        users.iter().all(|u| !u.contains("ALPHA-BODY")),
        "{users:#?}"
    );
}
