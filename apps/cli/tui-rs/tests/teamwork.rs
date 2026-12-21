mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use std::time::Duration;

use metacodes_tui::app::Event;
use metacodes_tui::app::preview;
use metacodes_tui::app::teamwork::APPROVE_PROMPT;
use metacodes_tui::app::teamwork::CANCEL_PENDING;
use metacodes_tui::app::teamwork::EDIT_PROMPT;
use metacodes_tui::app::teamwork::PREPARING;
use metacodes_tui::commands::teamwork::PREVIEW_OFF;
use metacodes_tui::commands::teamwork::USAGE;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Slot;
use metacodes_tui::transcript::CellKind;

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn last(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

#[test]
fn teamwork_status_reads_the_run_and_a_new_run_needs_the_preview() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    send(&mut d, "/teamwork fix the flaky test");
    assert_eq!(last(&d), (CellKind::ResultDanger, PREVIEW_OFF.into()));
    send(&mut d, "/teamwork status");
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            format!("No teamwork run in this session. {USAGE}")
        )
    );

    d.kernel.json.insert(
        Slot::TeamworkSnapshot,
        Ok("{\"run_id\":\"run-1\",\"state\":\"running\"}\n".into()),
    );
    send(&mut d, "/teamwork status run-1");
    assert!(d.kernel.calls.contains(&Call::Json(
        Slot::TeamworkSnapshot,
        r#"{"run_id":"run-1"}"#.into()
    )));
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            r#"{"run_id":"run-1","state":"running"}"#.into()
        )
    );

    d.kernel.json.insert(
        Slot::TeamworkSnapshot,
        Err("InvalidArgument: invalid_run_id".into()),
    );
    send(&mut d, "/teamwork status Bad");
    assert_eq!(
        last(&d),
        (CellKind::ResultDanger, "Invalid run id: Bad".into())
    );
    d.kernel.json.insert(
        Slot::TeamworkSnapshot,
        Err("InvalidArgument: run_not_found".into()),
    );
    send(&mut d, "/teamwork status run-2");
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "/teamwork status run-2: InvalidArgument: run_not_found".into()
        )
    );

    d.event(Event::Paste("/te".into()));
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert!(!names.contains(&"/teamwork"), "{names:?}");
}

fn snapshot_calls(d: &Driver) -> Vec<String> {
    d.kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Json(Slot::TeamworkSnapshot, request) => Some(request.clone()),
            _ => None,
        })
        .collect()
}

fn prepare_calls(d: &Driver) -> Vec<String> {
    d.kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Json(Slot::TeamworkPrepare, request) => Some(request.clone()),
            _ => None,
        })
        .collect()
}

#[test]
fn a_request_that_begins_with_status_is_a_request_and_a_run_id_is_still_a_query() {
    for request in [
        "status 把状态页重写一遍",
        "status the status page needs a rewrite",
    ] {
        let (mut d, _home) = previewed();
        send(&mut d, &format!("/teamwork {request}"));
        assert_eq!(snapshot_calls(&d), Vec::<String>::new(), "{request}");
        assert_eq!(
            prepare_calls(&d),
            vec![serde_json::json!({ "request": request }).to_string()],
            "{request}"
        );
        assert_eq!(d.state.transcript.cells().last().unwrap().text, PREPARING);
    }

    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    send(&mut d, "/teamwork status 把状态页重写一遍");
    assert_eq!(last(&d), (CellKind::ResultDanger, PREVIEW_OFF.into()));
    assert_eq!(snapshot_calls(&d), Vec::<String>::new());

    let (mut d, _home) = previewed();
    d.kernel.json.insert(
        Slot::TeamworkSnapshot,
        Ok("{\"run_id\":\"run-1\",\"state\":\"running\"}\n".into()),
    );
    for (line, id) in [
        ("/teamwork status run-1", "run-1"),
        ("/teamwork status  r_2-x ", "r_2-x"),
        ("/teamwork status Bad", "Bad"),
        ("/teamwork status run.1", "run.1"),
    ] {
        send(&mut d, line);
        assert_eq!(
            snapshot_calls(&d).last(),
            Some(&serde_json::json!({ "run_id": id }).to_string()),
            "{line}"
        );
    }
    assert_eq!(prepare_calls(&d), Vec::<String>::new());
    assert!(d.state.teamwork.is_none());
}

#[test]
fn teamwork_arguments_are_a_session_status_a_run_status_or_a_request() {
    use metacodes_tui::commands::teamwork::Invocation;
    use metacodes_tui::commands::teamwork::parse;
    for (args, expected) in [
        ("status", Invocation::SessionStatus),
        ("status \t ", Invocation::SessionStatus),
        ("status\trun-1", Invocation::RunStatus("run-1")),
        ("status run-1", Invocation::RunStatus("run-1")),
        ("status run 1", Invocation::Request("status run 1")),
        ("status\t状态页", Invocation::Request("status\t状态页")),
        ("status\nrun-1", Invocation::RunStatus("run-1")),
        ("status\r\n", Invocation::SessionStatus),
        ("statuses run-1", Invocation::Request("statuses run-1")),
        (
            "fix the flaky test",
            Invocation::Request("fix the flaky test"),
        ),
        ("", Invocation::Request("")),
    ] {
        assert_eq!(parse(args), expected, "{args:?}");
    }
}

#[test]
fn during_a_reply_a_status_request_waits_and_a_status_query_runs_at_once() {
    use metacodes_tui::app::during_reply;
    use metacodes_tui::commands::DuringReply;
    let (d, _home) = previewed();
    for (line, expected) in [
        ("/teamwork status", DuringReply::Now),
        ("/teamwork status run-1", DuringReply::Now),
        ("/teamwork status Bad", DuringReply::Now),
        ("/teamwork status 把状态页重写一遍", DuringReply::AfterReply),
        (
            "/teamwork status the status page needs a rewrite",
            DuringReply::AfterReply,
        ),
        ("/teamwork statusbar is wrong", DuringReply::AfterReply),
    ] {
        assert_eq!(during_reply(&d.state, line), Some(expected), "{line}");
    }
}

fn key(d: &mut Driver, code: KeyCode, modifiers: KeyModifiers) {
    d.event(Event::Key(KeyEvent::new(code, modifiers)));
}

fn texts(lines: Vec<ratatui::text::Line<'static>>) -> Vec<String> {
    lines
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect()
}

fn activity(d: &Driver) -> Vec<String> {
    texts(metacodes_tui::view::activity_lines(&d.state, 100))
}

fn overlay(d: &Driver) -> Vec<String> {
    metacodes_tui::view::overlay_lines(&d.state, 100)
        .map(texts)
        .unwrap_or_default()
}

fn shows(d: &Driver, text: &str) -> bool {
    overlay(d).iter().any(|l| l.trim() == text)
}

fn later(d: &mut Driver) {
    d.state.clock += Duration::from_secs(3);
    d.event(Event::Tick);
}

fn previewed() -> (Driver, tempfile::TempDir) {
    let home = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    d.state.preview = preview::TEAMWORK;
    d.state.state_root = Some(home.path().to_path_buf());
    d.kernel.json.insert(
        Slot::TeamworkPrepare,
        Ok(r#"{"run_id":"run-7","request":"fix the flaky test","skip_interview":false,"terms":"Budget: $5.00 for the whole run."}"#.into()),
    );
    (d, home)
}

fn interviewed(d: &mut Driver, json: &str) {
    d.event(Event::Kernel(KernelMsg::TeamworkInterviewed(Ok(
        json.into()
    ))));
}

const DRAFTED: &str =
    r#"{"run_id":"run-7","outcome":"drafted","proposal":"Make the flaky test deterministic."}"#;

fn start_calls(d: &Driver) -> Vec<String> {
    d.kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Json(Slot::TeamworkStart, request) => Some(request.clone()),
            _ => None,
        })
        .collect()
}

#[test]
fn teamwork_run_prepares_interviews_in_the_background_and_starts_an_edited_task() {
    let (mut d, home) = previewed();
    d.event(Event::Paste("/te".into()));
    let names: Vec<&str> = d.state.slash_menu().iter().map(|c| c.name).collect();
    assert!(names.contains(&"/teamwork"), "{names:?}");
    d.state.composer.set_text("");

    send(&mut d, "/teamwork");
    key(&mut d, KeyCode::Enter, KeyModifiers::NONE);
    assert_eq!(last(&d), (CellKind::CommandResult, USAGE.into()));

    send(&mut d, "/teamwork fix the flaky test");
    let cells = d.state.transcript.cells();
    assert_eq!(cells[cells.len() - 1].text, PREPARING);
    assert!(d.kernel.calls.contains(&Call::Json(
        Slot::TeamworkPrepare,
        r#"{"request":"fix the flaky test"}"#.into()
    )));
    assert!(
        d.kernel
            .calls
            .contains(&Call::TeamworkInterview(r#"{"run_id":"run-7"}"#.into()))
    );
    assert!(overlay(&d).is_empty());
    let board = activity(&d);
    assert!(
        board.contains(&"⏺ Teamwork · fix the flaky test".to_string()),
        "{board:?}"
    );
    assert!(
        board.contains(&"   0/0 done · $0.00 / $0.00 · interviewing".to_string()),
        "{board:?}"
    );

    d.kernel.json.insert(
        Slot::TeamworkSnapshot,
        Err("InvalidArgument: run_not_found".into()),
    );
    later(&mut d);
    assert!(d.kernel.calls.contains(&Call::Json(
        Slot::TeamworkSnapshot,
        r#"{"run_id":"run-7"}"#.into()
    )));

    send(&mut d, "/teamwork another task");
    assert_eq!(
        last(&d),
        (
            CellKind::ResultWarn,
            "Teamwork run run-7 is still running. Check it with /teamwork status.".into()
        )
    );

    interviewed(&mut d, DRAFTED);
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Proposed task\n\nMake the flaky test deterministic.\n\nBudget: $5.00 for the whole run.".into()
        )
    );
    assert!(shows(&d, APPROVE_PROMPT.trim_end()));

    key(&mut d, KeyCode::Char('e'), KeyModifiers::NONE);
    assert!(shows(&d, EDIT_PROMPT));
    d.event(Event::Paste("Fix it by seeding the clock.".into()));
    d.kernel.json.insert(
        Slot::TeamworkStart,
        Ok(r#"{"run_id":"run-7","outcome":"started"}"#.into()),
    );
    key(&mut d, KeyCode::Enter, KeyModifiers::NONE);
    assert_eq!(
        start_calls(&d),
        vec![
            r#"{"decision":"approve","run_id":"run-7","text":"Fix it by seeding the clock."}"#
                .to_string()
        ]
    );
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Teamwork run run-7 has started in the background. Ask about its progress at any time: /teamwork status".into()
        )
    );
    assert!(overlay(&d).is_empty());

    d.kernel.json.insert(
        Slot::TeamworkSnapshot,
        Ok(r#"{"run_id":"run-7","state":"implementing","budget":{"cap_usd":5,"spent_usd":1.25},"seats":[{"id":"planner-1","role":"planner","harness":"metacodes","status":"done"},{"id":"coder-1","role":"coder","harness":"claude_code","status":"working"}]}"#.into()),
    );
    later(&mut d);
    let board = activity(&d);
    assert_eq!(
        board[board.len() - 4..].to_vec(),
        vec![
            "⏺ Teamwork · Fix it by seeding the clock.".to_string(),
            "   1/2 done · $1.25 / $5.00 · implementing".into(),
            "   ├ planner-1 · metacodes · done".into(),
            "   └ coder-1 · Claude Code · working".into(),
        ]
    );
    let polls = d.kernel.calls.len();
    d.event(Event::Tick);
    assert_eq!(d.kernel.calls.len(), polls);
    assert_eq!(
        metacodes_tui::app::teamwork::exit_note(&d.state).as_deref(),
        Some(
            "Teamwork run run-7 was cancelled with this session. Continue it with: metacodes --preview teamwork resume run-7 --approve (under the same permission mode and sandbox settings)\n"
        )
    );

    send(&mut d, "/teamwork status");
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "⏺ Teamwork · Fix it by seeding the clock.\n   1/2 done · $1.25 / $5.00 · implementing\n   ├ planner-1 · metacodes · done\n   └ coder-1 · Claude Code · working".into()
        )
    );

    d.kernel.json.insert(
        Slot::TeamworkSnapshot,
        Ok(
            r#"{"run_id":"run-7","state":"done","budget":{"cap_usd":5,"spent_usd":2},"seats":[]}"#
                .into(),
        ),
    );
    later(&mut d);
    assert!(!activity(&d).iter().any(|l| l.contains("Teamwork")));
    assert_eq!(metacodes_tui::app::teamwork::exit_note(&d.state), None);
    let polls = d.kernel.calls.len();
    later(&mut d);
    assert_eq!(d.kernel.calls.len(), polls);
    drop(home);
}

#[test]
fn teamwork_reject_and_failed_interviews_start_nothing() {
    let (mut d, home) = previewed();
    let budget = home
        .path()
        .join("teamwork")
        .join("run-7")
        .join("budget.jsonl")
        .display()
        .to_string();
    d.kernel
        .json
        .insert(Slot::TeamworkInterview, Ok(DRAFTED.into()));
    d.kernel.json.insert(
        Slot::TeamworkStart,
        Ok(r#"{"run_id":"run-7","outcome":"rejected"}"#.into()),
    );
    send(&mut d, "/teamwork fix the flaky test");
    assert!(shows(&d, APPROVE_PROMPT.trim_end()));
    key(&mut d, KeyCode::Char('x'), KeyModifiers::NONE);
    assert!(start_calls(&d).is_empty());
    key(&mut d, KeyCode::Char('n'), KeyModifiers::NONE);
    assert_eq!(
        start_calls(&d),
        vec![r#"{"decision":"reject","run_id":"run-7"}"#.to_string()]
    );
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            format!("Rejected. Nothing was started. Any interview spend is recorded in {budget}.")
        )
    );
    assert!(overlay(&d).is_empty());

    send(&mut d, "/teamwork fix the flaky test");
    key(&mut d, KeyCode::Esc, KeyModifiers::NONE);
    assert_eq!(start_calls(&d).len(), 2);
    assert!(last(&d).1.starts_with("Rejected. Nothing was started."));

    for (outcome, what) in [
        (
            "interview_failed",
            "The interviewer did not produce a draft.",
        ),
        (
            "budget_exhausted",
            "The budget ran out during the interview.",
        ),
        ("aborted", "The interview was cancelled."),
    ] {
        d.kernel.json.insert(
            Slot::TeamworkInterview,
            Ok(format!(
                r#"{{"run_id":"run-7","outcome":"{outcome}","proposal":null}}"#
            )),
        );
        send(&mut d, "/teamwork fix the flaky test");
        assert_eq!(
            last(&d),
            (
                CellKind::CommandResult,
                format!("{what} Nothing was started. Any interview spend is recorded in {budget}.")
            )
        );
        assert!(d.state.teamwork.is_none());
        assert!(activity(&d).is_empty());
    }
    assert_eq!(start_calls(&d).len(), 2);

    d.kernel.json.insert(
        Slot::TeamworkPrepare,
        Err("InvalidArgument: preview_disabled".into()),
    );
    send(&mut d, "/teamwork fix the flaky test");
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "/teamwork failed: InvalidArgument: preview_disabled".into()
        )
    );
    assert!(d.state.teamwork.is_none());
}

#[test]
fn teamwork_ctrl_c_during_the_interview_rejects_the_draft_when_it_returns() {
    let (mut d, home) = previewed();
    let budget = home
        .path()
        .join("teamwork")
        .join("run-7")
        .join("budget.jsonl")
        .display()
        .to_string();
    send(&mut d, "/teamwork fix the flaky test");
    key(&mut d, KeyCode::Char('c'), KeyModifiers::CONTROL);
    assert_eq!(last(&d), (CellKind::ResultWarn, CANCEL_PENDING.into()));
    assert!(!d.quit);
    d.kernel.json.insert(
        Slot::TeamworkStart,
        Ok(r#"{"run_id":"run-7","outcome":"rejected"}"#.into()),
    );
    interviewed(&mut d, DRAFTED);
    assert_eq!(
        start_calls(&d),
        vec![r#"{"decision":"reject","run_id":"run-7"}"#.to_string()]
    );
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            format!(
                "The interview was cancelled. Nothing was started. Any interview spend is recorded in {budget}."
            )
        )
    );
    assert!(overlay(&d).is_empty());
    assert!(d.state.teamwork.is_none());
}

#[test]
fn preview_flags_pick_features_like_zig_and_read_config_json() {
    let mut s = preview::Setting::default();
    assert_eq!(s.apply_arg("--preview=teamwork"), Ok(true));
    assert_eq!(s.resolve(None), preview::TEAMWORK);
    let mut s = preview::Setting::default();
    assert_eq!(s.apply_arg("--preview=execute_code"), Ok(true));
    assert_eq!(s.resolve(None) & preview::TEAMWORK, 0);
    let mut s = preview::Setting::default();
    assert_eq!(s.apply_arg("--preview"), Ok(true));
    assert_eq!(s.apply_arg("--no-preview=teamwork"), Ok(true));
    assert_eq!(s.resolve(None), preview::ALL & !preview::TEAMWORK);
    assert_eq!(preview::Setting::default().apply_arg("--model"), Ok(false));
    assert_eq!(
        preview::Setting::default().apply_arg("--preview=teamwork,nope"),
        Err("unknown preview feature in '--preview=teamwork,nope'".into())
    );

    let root = tempfile::tempdir().unwrap();
    assert_eq!(
        preview::resolve(preview::Setting::default(), Some(root.path())),
        0
    );
    std::fs::write(
        root.path().join("config.json"),
        r#"{"preview":{"teamwork":true}}"#,
    )
    .unwrap();
    assert_eq!(
        preview::resolve(preview::Setting::default(), Some(root.path())),
        preview::TEAMWORK
    );
    let mut off = preview::Setting::default();
    off.apply_arg("--no-preview=teamwork").unwrap();
    assert_eq!(preview::resolve(off, Some(root.path())), 0);
    std::fs::write(root.path().join("config.json"), r#"{"preview":true}"#).unwrap();
    assert_eq!(
        preview::resolve(preview::Setting::default(), Some(root.path())),
        preview::ALL
    );
}

#[test]
fn interview_finished_does_not_revert_once_offer_or_emit_run_finished() {
    use metacodes_tui::app::Effect;
    use metacodes_tui::app::dispatch;
    use metacodes_tui::app::model_picker::Commit;
    use metacodes_tui::app::model_picker::Scope;
    use std::time::Instant;

    let make_commit = || Commit {
        offer_id: "next-offer".into(),
        revision: 1,
        display_name: "next".into(),
        controls: Vec::new(),
        effort_label: None,
        scope: Scope::Session,
    };

    let (mut d, _home) = previewed();
    send(&mut d, "/teamwork fix the flaky test");
    d.kernel.offer_in_use = Some("once-offer".into());
    d.kernel.restore_offer = Some("previous-offer".into());
    d.state.offer_in_use = Some("once-offer".into());
    d.state.pending_effort = Some(metacodes_tui::app::PendingEffort::Queued("high".into()));
    d.state.queued_commit = Some(make_commit());
    let offers_before = d.kernel.offers_asked;

    let fx = dispatch(
        &mut d.state,
        Event::Kernel(KernelMsg::TeamworkInterviewed(Ok(DRAFTED.into()))),
        Instant::now(),
    );
    assert!(
        !fx.iter().any(|e| matches!(e, Effect::RunFinished)),
        "TeamworkInterviewed must not emit Effect::RunFinished: {fx:?}"
    );
    assert!(
        fx.iter().any(|e| matches!(e, Effect::InterviewFinished)),
        "TeamworkInterviewed must emit Effect::InterviewFinished: {fx:?}"
    );

    let (mut d2, _home2) = previewed();
    send(&mut d2, "/teamwork fix the flaky test");
    d2.kernel.offer_in_use = Some("once-offer".into());
    d2.kernel.restore_offer = Some("previous-offer".into());
    d2.state.offer_in_use = Some("once-offer".into());
    d2.state.pending_effort = Some(metacodes_tui::app::PendingEffort::Queued("high".into()));
    d2.state.queued_commit = Some(make_commit());
    interviewed(&mut d2, DRAFTED);

    assert_eq!(d2.kernel.runs_finished, 0);
    assert_eq!(d2.kernel.offer_in_use.as_deref(), Some("once-offer"));
    assert_eq!(d2.kernel.restore_offer.as_deref(), Some("previous-offer"));
    assert_eq!(d2.state.offer_in_use.as_deref(), Some("once-offer"));
    assert_eq!(
        d2.state.pending_effort,
        Some(metacodes_tui::app::PendingEffort::Queued("high".into()))
    );
    assert!(d2.state.queued_commit.is_some());
    assert_eq!(d2.kernel.offers_asked, offers_before);

    let (mut d3, _home3) = previewed();
    send(&mut d3, "/teamwork fix the flaky test");
    d3.kernel.offer_in_use = Some("once-offer".into());
    d3.kernel.restore_offer = Some("previous-offer".into());
    d3.state.offer_in_use = Some("once-offer".into());
    d3.state.pending_effort = Some(metacodes_tui::app::PendingEffort::Queued("high".into()));
    d3.state.queued_commit = Some(make_commit());
    d3.event(Event::Kernel(KernelMsg::TeamworkInterviewed(Err(
        "aborted".into(),
    ))));
    assert_eq!(d3.kernel.runs_finished, 0);
    assert_eq!(d3.kernel.offer_in_use.as_deref(), Some("once-offer"));
    assert_eq!(d3.kernel.restore_offer.as_deref(), Some("previous-offer"));
    assert_eq!(
        d3.state.pending_effort,
        Some(metacodes_tui::app::PendingEffort::Queued("high".into()))
    );
    assert!(d3.state.queued_commit.is_some());
    assert!(d3.kernel.inputs.is_empty());
}
