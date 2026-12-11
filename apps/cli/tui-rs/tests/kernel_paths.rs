mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;

use metacodes_tui::app::Event;
use metacodes_tui::app::preview;
use metacodes_tui::app::teamwork::APPROVE_PROMPT;
use metacodes_tui::app::teamwork::STILL_INTERVIEWING;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Slot;
use metacodes_tui::transcript::CellKind;

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    key(d, KeyCode::Enter);
}

fn key(d: &mut Driver, code: KeyCode) {
    d.event(Event::Key(KeyEvent::new(code, KeyModifiers::NONE)));
}

fn last(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

fn overlay(d: &Driver) -> Vec<String> {
    metacodes_tui::view::overlay_lines(&d.state, 100)
        .unwrap_or_default()
        .iter()
        .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
        .collect()
}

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

fn interview_calls(d: &Driver) -> usize {
    d.kernel
        .calls
        .iter()
        .filter(|c| matches!(c, Call::TeamworkInterview(_)))
        .count()
}

fn teamwork(prepared: &str) -> (Driver, tempfile::TempDir) {
    let home = tempfile::tempdir().unwrap();
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    d.state.preview = preview::TEAMWORK;
    d.state.state_root = Some(home.path().to_path_buf());
    d.kernel
        .json
        .insert(Slot::TeamworkPrepare, Ok(prepared.into()));
    d.kernel.json.insert(
        Slot::TeamworkStart,
        Ok(r#"{"run_id":"run-7","outcome":"started"}"#.into()),
    );
    (d, home)
}

fn interviewed(d: &mut Driver, json: &str) {
    d.event(Event::Kernel(KernelMsg::TeamworkInterviewed(Ok(
        json.into()
    ))));
}

#[test]
fn plain_approve_sends_no_text_so_the_kernel_keeps_the_draft() {
    let (mut d, _home) = teamwork(
        r#"{"run_id":"run-7","request":"tidy the tree","skip_interview":false,"terms":"Budget: $5.00"}"#,
    );
    send(&mut d, "/teamwork tidy the tree");
    interviewed(
        &mut d,
        r#"{"run_id":"run-7","outcome":"drafted","proposal":"Tidy the tree."}"#,
    );
    assert!(
        overlay(&d)
            .iter()
            .any(|l| l.trim() == APPROVE_PROMPT.trim_end())
    );
    key(&mut d, KeyCode::Char('y'));
    assert_eq!(
        start_calls(&d),
        vec![r#"{"decision":"approve","run_id":"run-7"}"#.to_string()]
    );
    assert!(last(&d).1.starts_with("Teamwork run run-7 has started"));
}

#[test]
fn skip_interview_shows_and_approves_the_kernels_proposal() {
    let (mut d, _home) = teamwork(
        r#"{"run_id":"run-7","request":"say \"hi\"","skip_interview":true,"terms":"Budget: $5.00"}"#,
    );
    send(&mut d, "/teamwork [skip-interview] say \"hi\"");
    interviewed(
        &mut d,
        r#"{"run_id":"run-7","outcome":"drafted","proposal":"say \"hi\""}"#,
    );
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Proposed task\n\nsay \"hi\"\n\nBudget: $5.00".into()
        )
    );
    key(&mut d, KeyCode::Char('y'));
    assert_eq!(
        start_calls(&d),
        vec![r#"{"decision":"approve","run_id":"run-7"}"#.to_string()]
    );
}

#[test]
fn a_request_with_quotes_and_a_backslash_goes_to_the_interviewer() {
    let (mut d, _home) = teamwork(
        r#"{"run_id":"run-7","request":"fix \"x\" in a\\b","skip_interview":false,"terms":"Budget: $5.00"}"#,
    );
    send(&mut d, "/teamwork fix \"x\" in a\\b");
    let prepares: Vec<String> = d
        .kernel
        .calls
        .iter()
        .filter_map(|c| match c {
            Call::Json(Slot::TeamworkPrepare, request) => Some(request.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(
        prepares,
        vec![r#"{"request":"fix \"x\" in a\\b"}"#.to_string()]
    );
    assert_eq!(interview_calls(&d), 1);
    assert!(start_calls(&d).is_empty());
    assert!(
        !d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.kind == CellKind::ResultWarn)
    );
    interviewed(
        &mut d,
        r#"{"run_id":"run-7","outcome":"drafted","proposal":"Fix \"x\" in a\\b."}"#,
    );
    assert_eq!(
        last(&d),
        (
            CellKind::CommandResult,
            "Proposed task\n\nFix \"x\" in a\\b.\n\nBudget: $5.00".into()
        )
    );
    key(&mut d, KeyCode::Char('y'));
    assert_eq!(
        start_calls(&d),
        vec![r#"{"decision":"approve","run_id":"run-7"}"#.to_string()]
    );
}

#[test]
fn a_prompt_during_the_interview_stays_in_the_input_box() {
    let (mut d, _home) = teamwork(
        r#"{"run_id":"run-7","request":"tidy the tree","skip_interview":false,"terms":"Budget: $5.00"}"#,
    );
    send(&mut d, "/teamwork tidy the tree");
    send(&mut d, "what is left?");
    assert!(d.kernel.inputs.is_empty());
    assert!(!d.state.is_generating());
    assert_eq!(d.state.composer.text(), "what is left?");
    assert_eq!(last(&d), (CellKind::ResultWarn, STILL_INTERVIEWING.into()));
    interviewed(
        &mut d,
        r#"{"run_id":"run-7","outcome":"drafted","proposal":"Tidy the tree."}"#,
    );
    key(&mut d, KeyCode::Char('n'));
    d.state.composer.set_text("");
    send(&mut d, "what is left?");
    assert_eq!(d.kernel.inputs, vec!["what is left?".to_string()]);
}

#[test]
fn an_empty_edit_goes_back_to_the_question() {
    let (mut d, _home) = teamwork(
        r#"{"run_id":"run-7","request":"tidy the tree","skip_interview":false,"terms":"Budget: $5.00"}"#,
    );
    send(&mut d, "/teamwork tidy the tree");
    interviewed(
        &mut d,
        r#"{"run_id":"run-7","outcome":"drafted","proposal":"Tidy the tree."}"#,
    );
    key(&mut d, KeyCode::Char('e'));
    d.event(Event::Paste("   ".into()));
    key(&mut d, KeyCode::Enter);
    assert!(start_calls(&d).is_empty());
    assert!(
        overlay(&d)
            .iter()
            .any(|l| l.trim() == APPROVE_PROMPT.trim_end())
    );
}

#[test]
fn a_refused_run_ends_the_turn_with_the_reason() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    d.kernel.refuse_run = Some("Busy".into());
    send(&mut d, "hello");
    assert!(!d.state.is_generating());
    assert_eq!(last(&d), (CellKind::Error, "Error: Busy".into()));
    key(&mut d, KeyCode::Esc);
    assert!(!d.state.is_generating());
}

const REMEMBERED: &str = "await-input\nassistant 记住了\nend\n";

fn remembered() -> Driver {
    let mut d = Driver::new(REMEMBERED, 100, 30, Path::new("/work/project"));
    send(&mut d, "pineapple");
    d.advance(2);
    assert!(!d.state.is_generating());
    d
}

fn cells(d: &Driver) -> Vec<(CellKind, String)> {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| (c.kind, c.text.clone()))
        .collect()
}

fn row_of(rows: &[String], needle: &str) -> usize {
    rows.iter()
        .position(|r| r.contains(needle))
        .unwrap_or_else(|| panic!("no row with {needle:?} in {rows:#?}"))
}

#[test]
fn a_refused_clear_leaves_the_conversation_on_screen_with_the_reason_under_it() {
    let mut d = remembered();
    d.state.loop_remaining = Some(3);
    d.state.goal_status = Some("active".into());
    let before = cells(&d);
    d.kernel.refuse_new_session = Some("Busy".into());
    send(&mut d, "/clear");

    let mut expected = before;
    expected.push((CellKind::User, "/clear".into()));
    expected.push((CellKind::ResultDanger, "/clear failed: Busy".into()));
    assert_eq!(cells(&d), expected);
    assert_eq!(d.state.loop_remaining, Some(3));
    assert_eq!(d.state.goal_status.as_deref(), Some("active"));
    assert_eq!(d.kernel.history.len(), 2, "{:#?}", d.kernel.history);

    let rows = d.rows();
    let asked = row_of(&rows, "pineapple");
    let answered = row_of(&rows, "记住了");
    let command = row_of(&rows, "/clear");
    let reason = row_of(&rows, "/clear failed: Busy");
    assert!(
        asked < answered && answered < command && command < reason,
        "{rows:#?}"
    );
}

#[test]
fn a_clear_the_kernel_accepts_restarts_the_screen_at_the_banner() {
    let mut d = remembered();
    d.state.loop_remaining = Some(3);
    d.state.goal_status = Some("active".into());
    send(&mut d, "/clear");

    let kinds: Vec<_> = d.state.transcript.cells().iter().map(|c| c.kind).collect();
    assert_eq!(kinds, vec![CellKind::Banner, CellKind::User]);
    assert_eq!(last(&d), (CellKind::User, "/clear".into()));
    assert_eq!(d.state.loop_remaining, None);
    assert_eq!(d.state.goal_status, None);
    assert!(d.kernel.history.is_empty(), "{:#?}", d.kernel.history);
    let rows = d.rows();
    assert!(!rows.iter().any(|r| r.contains("pineapple")), "{rows:#?}");
    assert!(!rows.iter().any(|r| r.contains("记住了")), "{rows:#?}");
}

#[test]
fn only_an_accepted_clear_erases_the_terminal() {
    use metacodes_tui::app::UiState;
    use metacodes_tui::app::run::Pending;
    use metacodes_tui::app::run::apply_all;
    use metacodes_tui::kernel::Kernel;
    use metacodes_tui::kernel::fake::FakeKernel;
    use metacodes_tui::kernel::fake::Pace;
    use metacodes_tui::kernel::fake::Script;

    for (refusal, erased) in [(Some("Busy"), false), (None, true)] {
        let mut kernel = FakeKernel::new(
            Script::parse("").unwrap(),
            Pace::Manual,
            std::sync::Arc::new(|_| {}),
        );
        kernel.refuse_new_session = refusal.map(str::to_string);
        let mut state = UiState::new(kernel.session_info(), 100, 30);
        state.push_banner();
        state.echo_user("pineapple");
        let mut pending = Pending::default();
        let fx = metacodes_tui::app::submit(&mut state, "/clear".into());
        apply_all(&mut state, fx, &mut kernel, &mut pending);
        assert_eq!(pending.clear, erased, "{refusal:?}");
        assert!(pending.dirty, "{refusal:?}");
        let kept = state
            .transcript
            .cells()
            .iter()
            .any(|c| c.text == "pineapple");
        assert_eq!(kept, !erased, "{refusal:?}");
    }
}

#[test]
fn a_failed_agent_stop_says_so_and_a_finished_one_counts_as_stopped() {
    use metacodes_tui::app::Effect;
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    d.kernel.refuse_cancel = Some("Busy".into());
    d.apply_effects(vec![Effect::StopAgent {
        id: "a1".into(),
        desc: "Explore".into(),
    }]);
    assert_eq!(
        last(&d),
        (
            CellKind::ResultDanger,
            "[could not stop agent Explore: Busy]".into()
        )
    );
    d.kernel.refuse_cancel = Some("InvalidState: the job has already ended".into());
    d.apply_effects(vec![Effect::StopAgent {
        id: "a1".into(),
        desc: "Explore".into(),
    }]);
    assert_eq!(
        last(&d),
        (CellKind::Warning, "[stopped agent Explore]".into())
    );
}

#[test]
fn an_unreadable_agent_output_shows_the_reason() {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    d.kernel.refuse_agent_output = Some("CoreError: spool gone".into());
    d.apply_effects(vec![metacodes_tui::app::Effect::FetchAgentOutput(
        "a1".into(),
    )]);
    assert_eq!(
        d.state.switcher.output,
        Some(("a1".to_string(), "[CoreError: spool gone]".to_string()))
    );
}

#[test]
fn config_problems_read_like_zig() {
    use metacodes_tui::kernel::ConfigProblems;
    assert_eq!(ConfigProblems::default().summary(), None);
    let problems = ConfigProblems {
        hooks: 2,
        skills: 1,
        agents: 0,
    };
    assert_eq!(
        problems.summary().as_deref(),
        Some("2 hooks, 1 skill · see /hooks /skills")
    );
    let one = ConfigProblems {
        hooks: 0,
        skills: 0,
        agents: 1,
    };
    assert_eq!(one.summary().as_deref(), Some("1 agent · see /agents"));
}

#[test]
fn doctor_and_banner_show_the_counted_problems() {
    use metacodes_tui::app::UiState;
    use metacodes_tui::kernel::SessionInfo;
    let info = SessionInfo {
        model_line: "m".into(),
        cwd: "/w".into(),
        banner_alerts: vec![
            "KG unavailable: unconfigured · metacodes doctor".into(),
            "config issues: 1 agent · see /agents".into(),
        ],
        config_problems: Some("1 agent · see /agents".into()),
        ..SessionInfo::default()
    };
    let mut state = UiState::new(info, 100, 30);
    state.push_banner();
    let banner = state.transcript.cells().last().unwrap().text.clone();
    assert_eq!(
        banner,
        "m\n/w\nKG unavailable: unconfigured · metacodes doctor\nconfig issues: 1 agent · see /agents"
    );
    let report = metacodes_tui::app::reports::doctor_report(&state);
    let lines: Vec<&str> = report.text().lines().collect();
    assert_eq!(lines[3], "Config problems:  1 agent · see /agents");
    if state.kitty {
        assert!(!lines[4].contains("modifyOtherKeys"), "{}", lines[4]);
    }
    state.kitty = true;
    let report = metacodes_tui::app::reports::doctor_report(&state);
    let keyboard = report.text().lines().nth(4).unwrap().to_string();
    if std::env::var_os("METACODES_NO_KEYBOARD_ENHANCEMENT").is_none() {
        assert!(
            keyboard.starts_with("Keyboard:         on (Kitty protocol, modifyOtherKeys) · "),
            "{keyboard}"
        );
    }
    assert_eq!(
        report.text().lines().nth(5),
        Some("Newline:          \\ + ⏎")
    );
    state.newline.handed = metacodes_tui::term::newline::Newline::parse("ctrl-j:tmux");
    let report = metacodes_tui::app::reports::doctor_report(&state);
    assert_eq!(
        report.text().lines().nth(5),
        Some("Newline:          ctrl + j · shift + ⏎ needs \"set -s extended-keys on\" in tmux")
    );
}

#[test]
fn the_real_loop_turns_refusals_into_visible_lines() {
    use metacodes_tui::app::Effect;
    use metacodes_tui::app::UiState;
    use metacodes_tui::app::run::Pending;
    use metacodes_tui::app::run::apply_all;
    use metacodes_tui::kernel::Kernel;
    use metacodes_tui::kernel::fake::FakeKernel;
    use metacodes_tui::kernel::fake::Pace;
    use metacodes_tui::kernel::fake::Script;
    let mut kernel = FakeKernel::new(
        Script::parse("").expect("script"),
        Pace::Manual,
        std::sync::Arc::new(|_| {}),
    );
    kernel.refuse_run = Some("Busy".into());
    kernel.refuse_new_session = Some("Busy".into());
    kernel.refuse_cancel = Some("Busy".into());
    let mut state = UiState::new(kernel.session_info(), 100, 30);
    let mut pending = Pending::default();
    let fx = metacodes_tui::app::submit(&mut state, "hello".into());
    apply_all(&mut state, fx, &mut kernel, &mut pending);
    assert!(!state.is_generating());
    let texts: Vec<String> = state
        .transcript
        .cells()
        .iter()
        .map(|c| c.text.clone())
        .collect();
    assert!(texts.contains(&"Error: Busy".to_string()), "{texts:?}");
    apply_all(
        &mut state,
        vec![
            Effect::NewSession,
            Effect::StopAgent {
                id: "a1".into(),
                desc: "Explore".into(),
            },
        ],
        &mut kernel,
        &mut pending,
    );
    let texts: Vec<String> = state
        .transcript
        .cells()
        .iter()
        .map(|c| c.text.clone())
        .collect();
    assert!(
        texts.contains(&"/clear failed: Busy".to_string()),
        "{texts:?}"
    );
    assert!(
        texts.contains(&"[could not stop agent Explore: Busy]".to_string()),
        "{texts:?}"
    );
}
