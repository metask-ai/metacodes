mod common;

use std::time::Duration;
use std::time::Instant;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use crossterm::event::MouseEvent;
use crossterm::event::MouseEventKind;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::agents::AgentView;
use metacodes_tui::app::dialog::Dialog;
use metacodes_tui::app::gate::Gate;
use metacodes_tui::app::gate::Timing;
use metacodes_tui::app::help::HelpDialog;
use metacodes_tui::app::help::Tab;
use metacodes_tui::app::skills::SkillsDialog;
use metacodes_tui::app::teamwork::Pending;
use metacodes_tui::app::teamwork::Stage;
use metacodes_tui::app::viewer::Viewer;
use metacodes_tui::kernel::UiRequest;
use metacodes_tui::kernel::event::AskOption;
use metacodes_tui::kernel::event::AskQuestion;
use metacodes_tui::transcript::CellKind;
use metacodes_tui::transcript::Transcript;

const AGENTS: &str = r#"event {"agent_lifecycle":{"spawned":{"id":"a1","agent_type":"Explore","desc":"Find the config","foreground":true}}}
event {"agent_lifecycle":{"spawned":{"id":"a2","agent_type":"Plan","desc":"Read the docs","foreground":true}}}"#;

fn key(code: KeyCode, modifiers: KeyModifiers) -> Event {
    Event::Key(KeyEvent::new(code, modifiers))
}

fn ask(labels: &[&str]) -> Dialog {
    let options = labels
        .iter()
        .map(|l| AskOption {
            label: (*l).into(),
            description: String::new(),
            preview: String::new(),
        })
        .collect();
    Dialog::new(
        UiRequest::AskQuestion(vec![AskQuestion {
            question: "Pick".into(),
            header: "Pick".into(),
            multi: false,
            options,
        }]),
        false,
    )
}

fn pending(stage: Stage) -> Pending {
    Pending {
        stage,
        request: String::new(),
        run_id: "run-1".into(),
        terms: String::new(),
        proposal: "Proposal".into(),
        edit: String::new(),
        cancelled: false,
        approved: None,
    }
}

fn generating_with_agents(dir: &std::path::Path) -> Driver {
    let mut d = Driver::new(
        &format!("user go\n{AGENTS}\nassistant working\nend\n"),
        80,
        30,
        dir,
    );
    d.advance(3);
    d
}

fn other_text(d: &Driver) -> String {
    match &d.state.dialog {
        Some(Dialog::Ask(ask)) => ask.states[0].other.clone(),
        _ => panic!("the question dialog should still be open"),
    }
}

fn has_clear(fx: &[Effect]) -> bool {
    fx.iter().any(|e| matches!(e, Effect::ClearAndRedraw))
}

#[cfg(unix)]
fn has_suspend(fx: &[Effect]) -> bool {
    fx.iter().any(|e| matches!(e, Effect::Suspend))
}

#[test]
fn a_viewer_on_top_of_a_dialog_takes_the_keys_and_the_hidden_dialog_does_not_answer() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.gate = Gate::new(Timing::IMMEDIATE);
    d.state.dialog = Some(ask(&["A", "B"]));
    d.state.viewer = Some(Viewer::build(&[], 100));
    d.event(key(KeyCode::Char('2'), KeyModifiers::NONE));
    assert!(d.state.dialog.is_some(), "a hidden dialog must not answer");
    assert!(d.state.viewer.is_some());
    d.event(key(KeyCode::Char('q'), KeyModifiers::NONE));
    assert!(d.state.viewer.is_none());
    assert!(d.state.dialog.is_some());
}

#[test]
fn skills_on_top_of_teamwork_takes_the_keys_and_the_hidden_approval_does_not_decide() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.skills_dialog = Some(SkillsDialog::new(None, Vec::new()));
    d.state.teamwork = Some(pending(Stage::Deciding));
    d.event(key(KeyCode::Char('y'), KeyModifiers::NONE));
    assert_eq!(
        d.state.teamwork.as_ref().map(|p| p.stage),
        Some(Stage::Deciding)
    );
}

#[test]
fn a_typed_text_is_not_reordered_behind_a_held_backspace_and_consecutive_backspaces_do_not_lock() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.gate = Gate::new(Timing::IMMEDIATE);
    d.state.dialog = Some(ask(&["A", "B"]));
    d.event(key(KeyCode::Down, KeyModifiers::NONE));
    d.event(key(KeyCode::Down, KeyModifiers::NONE));
    d.state.gate = Gate::new(Timing::INTERACTIVE);
    let t0 = Instant::now();
    let at = |ms: u64| t0 + Duration::from_millis(1000 + ms);
    let send = |d: &mut Driver, code: KeyCode, ms: u64| {
        let ev = KeyEvent::new(code, KeyModifiers::NONE);
        metacodes_tui::app::dispatch(&mut d.state, Event::Key(ev), at(ms));
    };
    d.state.gate.shown(t0);
    send(&mut d, KeyCode::Char('a'), 0);
    send(&mut d, KeyCode::Char('b'), 1);
    send(&mut d, KeyCode::Backspace, 100);
    send(&mut d, KeyCode::Char('c'), 105);
    assert_eq!(other_text(&d), "ac");
    send(&mut d, KeyCode::Backspace, 200);
    send(&mut d, KeyCode::Backspace, 205);
    send(&mut d, KeyCode::Char('z'), 300);
    assert_eq!(other_text(&d), "z");
}

#[test]
fn a_generating_draft_down_arrow_does_not_open_the_agent_switcher() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = generating_with_agents(dir.path());
    d.event(Event::Paste("draft".into()));
    d.event(key(KeyCode::Down, KeyModifiers::NONE));
    assert_eq!(d.state.switcher.view, AgentView::Closed);
}

#[test]
fn an_open_agent_switcher_lets_ctrl_l_through_to_the_app() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = generating_with_agents(dir.path());
    d.event(key(KeyCode::Down, KeyModifiers::NONE));
    assert_eq!(d.state.switcher.view, AgentView::List);
    let now = d.state.clock;
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        key(KeyCode::Char('l'), KeyModifiers::CONTROL),
        now,
    );
    assert!(has_clear(&fx), "Ctrl+L was swallowed: {fx:?}");
}

#[test]
fn ctrl_n_does_not_reject_and_ctrl_y_does_not_approve_a_proposal() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.teamwork = Some(pending(Stage::Deciding));
    d.event(key(KeyCode::Char('n'), KeyModifiers::CONTROL));
    assert_eq!(
        d.state.teamwork.as_ref().map(|p| p.stage),
        Some(Stage::Deciding)
    );
    d.event(key(KeyCode::Char('y'), KeyModifiers::CONTROL));
    assert_eq!(
        d.state.teamwork.as_ref().map(|p| p.stage),
        Some(Stage::Deciding)
    );
}

#[test]
fn page_keys_leave_the_approval_so_the_transcript_can_scroll_the_proposal() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.teamwork = Some(pending(Stage::Deciding));
    let ev = KeyEvent::new(KeyCode::PageUp, KeyModifiers::NONE);
    assert!(metacodes_tui::app::teamwork::key(&mut d.state, ev).is_none());
}

#[test]
fn the_edit_line_takes_no_alt_or_control_characters() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.teamwork = Some(pending(Stage::Editing));
    d.event(key(KeyCode::Char('x'), KeyModifiers::ALT));
    d.event(key(KeyCode::Char('\u{1}'), KeyModifiers::NONE));
    d.event(key(KeyCode::Char('o'), KeyModifiers::NONE));
    assert_eq!(
        d.state.teamwork.as_ref().map(|p| p.edit.clone()),
        Some("o".to_string())
    );
}

#[test]
fn a_paste_while_help_viewer_or_the_switcher_is_open_does_not_reach_the_composer() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.help_dialog = Some(HelpDialog::new(0));
    d.event(Event::Paste("help-paste".into()));
    assert!(d.state.composer.text().is_empty(), "help paste leaked");

    d.state.help_dialog = None;
    d.state.viewer = Some(Viewer::build(&[], 100));
    d.event(Event::Paste("viewer-paste".into()));
    assert!(d.state.composer.text().is_empty(), "viewer paste leaked");

    d.state.viewer = None;
    d.state.switcher.view = AgentView::List;
    d.event(Event::Paste("switcher-paste".into()));
    assert!(d.state.composer.text().is_empty(), "switcher paste leaked");
}

#[test]
fn a_wheel_over_help_does_not_scroll_the_conversation_behind_it() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.mouse = true;
    for i in 0..60 {
        d.state
            .transcript
            .push(CellKind::Assistant, &format!("line {i}"));
    }
    d.state.transcript.scroll_to_bottom();
    d.state.help_dialog = Some(HelpDialog::new(0));
    let wheel = MouseEvent {
        kind: MouseEventKind::ScrollUp,
        column: 0,
        row: 0,
        modifiers: KeyModifiers::NONE,
    };
    d.event(Event::Mouse(wheel));
    assert!(
        d.state.transcript.is_following(),
        "wheel scrolled behind help"
    );
}

#[test]
fn scrolling_up_at_the_top_of_a_short_conversation_keeps_following_the_bottom() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.transcript = Transcript::new();
    d.state.transcript.push(CellKind::Assistant, "only line");
    d.state.transcript.scroll_up_by(80, 20, 5);
    assert!(d.state.transcript.is_following());
}

#[test]
fn ctrl_l_clears_the_screen_while_help_is_open() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.help_dialog = Some(HelpDialog::new(0));
    let now = d.state.clock;
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        key(KeyCode::Char('l'), KeyModifiers::CONTROL),
        now,
    );
    assert!(has_clear(&fx), "Ctrl+L was swallowed: {fx:?}");
}

#[cfg(unix)]
#[test]
fn ctrl_z_suspends_while_a_question_dialog_or_the_viewer_is_open() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.gate = Gate::new(Timing::IMMEDIATE);
    d.state.dialog = Some(ask(&["A"]));
    let now = d.state.clock;
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        key(KeyCode::Char('z'), KeyModifiers::CONTROL),
        now,
    );
    assert!(
        has_suspend(&fx),
        "Ctrl+Z was swallowed by the dialog: {fx:?}"
    );

    d.state.dialog = None;
    d.state.viewer = Some(Viewer::build(&[], 100));
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        key(KeyCode::Char('z'), KeyModifiers::CONTROL),
        now,
    );
    assert!(
        has_suspend(&fx),
        "Ctrl+Z was swallowed by the viewer: {fx:?}"
    );
}

#[test]
fn up_in_the_commands_tab_moves_after_a_taller_window_shows_the_whole_list() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 200, dir.path());
    d.state.help_dialog = Some(HelpDialog {
        tab: Tab::Commands,
        top: 3,
        preview: 0,
    });
    d.event(key(KeyCode::Up, KeyModifiers::NONE));
    assert_eq!(d.state.help_dialog.as_ref().map(|h| h.top), Some(0));
}

#[test]
fn a_paste_with_the_model_picker_open_over_the_switcher_reaches_the_picker() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = generating_with_agents(dir.path());
    d.event(key(KeyCode::Down, KeyModifiers::NONE));
    assert_eq!(d.state.switcher.view, AgentView::List);
    d.event(key(KeyCode::Char('o'), KeyModifiers::CONTROL));
    assert!(
        d.state.picker.is_some(),
        "Ctrl+O should open the model picker"
    );
    d.event(Event::Paste("zz".into()));
    assert_eq!(d.state.picker.as_ref().unwrap().filter, "zz");
}

#[test]
fn ctrl_x_does_not_arm_a_prefix_while_a_teamwork_approval_is_open() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.teamwork = Some(pending(Stage::Deciding));
    let now = d.state.clock;
    metacodes_tui::app::dispatch(
        &mut d.state,
        key(KeyCode::Char('x'), KeyModifiers::CONTROL),
        now,
    );
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        key(KeyCode::Char('k'), KeyModifiers::CONTROL),
        now,
    );
    assert!(
        !fx.iter().any(|e| matches!(e, Effect::KillBackground)),
        "{fx:?}"
    );
}

#[test]
fn ctrl_x_ctrl_k_with_the_viewer_on_top_goes_only_to_the_viewer() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.viewer = Some(Viewer::build(&[], 100));
    let now = d.state.clock;
    metacodes_tui::app::dispatch(
        &mut d.state,
        key(KeyCode::Char('x'), KeyModifiers::CONTROL),
        now,
    );
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        key(KeyCode::Char('k'), KeyModifiers::CONTROL),
        now,
    );
    assert!(
        !fx.iter().any(|e| matches!(e, Effect::KillBackground)),
        "{fx:?}"
    );
    assert!(d.state.viewer.is_some(), "the viewer stays open");
    assert!(!d.state.ctrl_x, "the prefix is not armed under the viewer");
}

#[test]
fn a_paste_reaches_the_teamwork_edit_line_over_the_agent_switcher() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.teamwork = Some(pending(Stage::Editing));
    d.state.switcher.view = AgentView::List;
    d.event(Event::Paste("zz".into()));
    assert_eq!(
        d.state.teamwork.as_ref().map(|p| p.edit.clone()),
        Some("zz".to_string())
    );
}

#[test]
fn a_character_right_after_a_held_key_that_leaves_the_text_field_does_not_answer() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.state.gate = Gate::new(Timing::IMMEDIATE);
    d.state.dialog = Some(ask(&["A", "B"]));
    d.event(key(KeyCode::Down, KeyModifiers::NONE));
    d.event(key(KeyCode::Down, KeyModifiers::NONE));
    d.state.gate = Gate::new(Timing::INTERACTIVE);
    let t0 = Instant::now();
    let at = |ms: u64| t0 + Duration::from_millis(1000 + ms);
    d.state.gate.shown(t0);
    metacodes_tui::app::dispatch(&mut d.state, key(KeyCode::Up, KeyModifiers::NONE), at(0));
    let fx = metacodes_tui::app::dispatch(
        &mut d.state,
        key(KeyCode::Char('1'), KeyModifiers::NONE),
        at(5),
    );
    assert!(
        !fx.iter().any(|e| matches!(e, Effect::Answer(_))),
        "the character after the held key answered the dialog: {fx:?}"
    );
    assert!(
        d.state.dialog.is_some(),
        "the character after the held key answered the dialog"
    );
}

#[test]
fn a_paste_with_help_open_over_the_model_picker_does_not_reach_the_picker() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new("user go\nassistant done\nend\n", 100, 40, dir.path());
    d.event(key(KeyCode::Char('o'), KeyModifiers::CONTROL));
    assert!(
        d.state.picker.is_some(),
        "Ctrl+O should open the model picker"
    );
    d.state.help_dialog = Some(HelpDialog::new(0));
    d.event(Event::Paste("zz".into()));
    assert_eq!(
        d.state.picker.as_ref().unwrap().filter,
        "",
        "the paste reached the picker under help"
    );
    assert!(
        d.state.composer.text().is_empty(),
        "paste leaked to the composer"
    );
}

fn type_slowly(d: &mut Driver, text: &str) {
    for c in text.chars() {
        d.event(key(KeyCode::Char(c), KeyModifiers::NONE));
        d.state.clock += Duration::from_millis(80);
        d.event(Event::Tick);
    }
}

fn draft_row(d: &Driver) -> Option<String> {
    d.rows().into_iter().find(|r| r.starts_with("❯ keep me"))
}

#[test]
fn reply_draft_survives_permission_dialog_and_help_opened_in_a_reply_lets_the_next_key_through() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = Driver::new(
        "user go\nassistant working\npermission Write {\"file_path\":\"note.txt\",\"content\":\"x\"}\nassistant done\nend\n",
        80,
        30,
        dir.path(),
    );
    d.advance(2);
    assert!(d.state.is_generating());
    type_slowly(&mut d, "keep me");
    assert_eq!(d.state.composer.text(), "keep me");
    d.advance(1);
    assert!(
        matches!(d.state.dialog, Some(Dialog::Permission(_))),
        "{:#?}",
        d.rows()
    );
    assert_eq!(d.state.composer.text(), "keep me");
    d.event(key(KeyCode::Char('y'), KeyModifiers::NONE));
    assert!(d.state.dialog.is_none(), "{:#?}", d.rows());
    assert_eq!(d.kernel.answers.len(), 1);
    assert!(d.state.is_generating());
    assert_eq!(
        draft_row(&d).as_deref(),
        Some("❯ keep me"),
        "{:#?}",
        d.rows()
    );
    type_slowly(&mut d, "!");
    assert_eq!(
        draft_row(&d).as_deref(),
        Some("❯ keep me!"),
        "{:#?}",
        d.rows()
    );
    d.event(key(KeyCode::Enter, KeyModifiers::NONE));
    d.advance(2);
    assert_eq!(d.kernel.inputs, ["go", "keep me!"]);

    let mut d = generating_with_agents(dir.path());
    d.event(key(KeyCode::Char('?'), KeyModifiers::NONE));
    assert!(d.state.help_open);
    d.advance(3);
    assert!(!d.state.is_generating());
    type_slowly(&mut d, "h");
    assert_eq!(d.state.composer.text(), "h");
    assert!(!d.state.help_open);
}

#[test]
fn an_agent_list_opened_in_a_reply_does_not_swallow_the_next_prompt() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = generating_with_agents(dir.path());
    d.event(key(KeyCode::Down, KeyModifiers::NONE));
    assert_eq!(d.state.switcher.view, AgentView::List);
    d.advance(3);
    assert!(!d.state.is_generating());
    type_slowly(&mut d, "h");
    assert_eq!(d.state.composer.text(), "h", "{:#?}", d.rows());
    assert_eq!(d.state.switcher.view, AgentView::Closed);
}

#[test]
fn help_opened_in_a_reply_is_closed_at_the_next_prompt() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = generating_with_agents(dir.path());
    d.event(key(KeyCode::Char('?'), KeyModifiers::NONE));
    assert!(d.state.help_open);
    d.advance(3);
    assert!(!d.state.is_generating());
    assert!(!d.state.help_open, "{:#?}", d.rows());
}

#[test]
fn an_agent_output_opened_in_a_reply_does_not_swallow_the_next_prompt() {
    let dir = tempfile::tempdir().unwrap();
    let mut d = generating_with_agents(dir.path());
    d.event(key(KeyCode::Down, KeyModifiers::NONE));
    d.event(key(KeyCode::Down, KeyModifiers::NONE));
    d.event(key(KeyCode::Enter, KeyModifiers::NONE));
    assert_eq!(d.state.switcher.view, AgentView::Viewing);
    d.advance(3);
    assert!(!d.state.is_generating());
    type_slowly(&mut d, "h");
    assert_eq!(d.state.composer.text(), "h", "{:#?}", d.rows());
    assert_eq!(d.state.switcher.view, AgentView::Closed);
}
