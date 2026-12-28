mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Effect;
use metacodes_tui::app::Event;
use metacodes_tui::app::Phase;
use metacodes_tui::app::dialog::Dialog;
use metacodes_tui::app::dispatch;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::StopReason;
use metacodes_tui::kernel::UiResponse;
use metacodes_tui::kernel::event::ASK_CHAT_SENTINEL;
use metacodes_tui::kernel::event::PermissionChoice;
use metacodes_tui::term::newline::Newline;
use metacodes_tui::transcript::CellKind;
use metacodes_tui::view;

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn ctrl(c: char) -> Event {
    Event::Key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::CONTROL))
}

fn driver(script: &str) -> Driver {
    Driver::new(script, 80, 24, Path::new("/work/project"))
}

fn last(d: &Driver) -> (CellKind, String) {
    let cell = d.state.transcript.cells().last().unwrap();
    (cell.kind, cell.text.clone())
}

fn type_and_submit(d: &mut Driver, text: &str) -> Vec<Effect> {
    d.event(Event::Paste(text.into()));
    let now = d.state.clock;
    dispatch(&mut d.state, key(KeyCode::Enter), now)
}

#[test]
fn startup_shows_the_banner() {
    let d = driver("");
    let cell = &d.state.transcript.cells()[0];
    assert_eq!(cell.kind, CellKind::Banner);
    assert!(cell.title.starts_with(" metacodes v"));
    assert!(cell.text.contains("/work/project"));
}

#[test]
fn submit_echoes_the_user_and_starts_a_run() {
    let mut d = driver("");
    let fx = type_and_submit(&mut d, "hello 世界");
    assert_eq!(
        fx,
        vec![Effect::RunInput("hello 世界".into()), Effect::RedrawNow]
    );
    assert_eq!(d.state.composer.text(), "");
    assert_eq!(last(&d), (CellKind::User, "hello 世界".into()));
    assert!(d.state.is_generating());
    assert_eq!(d.state.history, vec!["hello 世界".to_string()]);
}

#[test]
fn newline_keys_do_not_submit() {
    for modifiers in [
        KeyModifiers::SHIFT,
        KeyModifiers::ALT,
        KeyModifiers::CONTROL,
    ] {
        let mut d = driver("");
        d.event(Event::Paste("a".into()));
        d.event(Event::Key(KeyEvent::new(KeyCode::Enter, modifiers)));
        assert_eq!(d.state.composer.text(), "a\n");
        assert!(!d.state.is_generating());
    }
    let mut d = driver("");
    d.event(Event::Paste("a\\".into()));
    d.event(key(KeyCode::Enter));
    assert_eq!(d.state.composer.text(), "a\n");
}

#[test]
fn ctrl_j_starts_a_new_line_and_ctrl_m_submits() {
    let mut d = driver("");
    d.event(Event::Paste("go".into()));
    d.event(ctrl('j'));
    assert_eq!(d.state.composer.text(), "go\n");
    assert!(!d.state.is_generating());
    assert!(d.kernel.inputs.is_empty());

    d.event(Event::Paste("on".into()));
    d.event(ctrl('m'));
    assert_eq!(last(&d), (CellKind::User, "go\non".into()));
    assert_eq!(d.kernel.inputs, vec!["go\non".to_string()]);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn streamed_text_lands_in_one_assistant_cell_and_discarded_segments_vanish() {
    let retry = r#"event {"retry_notice":{"attempt":1,"max":4,"delay_ms":1500,"retracted_visible_output":true}}"#;
    let mut d = driver("user q\nassistant 第一段\nstream ，接着\nend\n");
    d.advance(3);
    assert_eq!(last(&d), (CellKind::Assistant, "第一段，接着".into()));
    assert!(d.state.is_generating());
    d.advance(1);
    assert!(!d.state.is_generating());
    let mut d = driver(&format!(
        "user q\nassistant 撤回的\nevent {{\"output_segment_end\":{{\"index\":0,\"turn\":1,\"group\":0,\"disposition\":\"discarded\",\"bytes\":9}}}}\n{retry}\n"
    ));
    d.advance(4);
    let cells = d.state.transcript.cells();
    assert_eq!(cells[cells.len() - 2].text, "撤回的");
    assert_eq!(
        last(&d),
        (
            CellKind::Notice,
            "The reply above was cut off. Starting it again.".into()
        )
    );
}

const MOVED_TO_CHAT: &str = "Metask serves GLM-5.3-Flash-Nice on Chat Completions, not Messages: this session now sends it to Chat Completions.";

#[test]
fn a_kernel_notification_is_shown_in_the_transcript_as_it_arrives() {
    let mut d = driver(&format!(
        "user q\nevent {}\nassistant 好\nend\n",
        serde_json::json!({ "notification": { "message": MOVED_TO_CHAT } })
    ));
    d.advance(2);
    assert_eq!(last(&d), (CellKind::Warning, MOVED_TO_CHAT.into()));
    d.advance(2);
    assert!(!d.state.is_generating());
    let shown = d.rows().join("\n");
    assert!(
        shown.contains("Metask serves GLM-5.3-Flash-Nice on Chat"),
        "{shown}"
    );
    assert!(shown.contains("好"), "{shown}");
}

#[test]
fn a_kernel_notification_with_control_characters_reaches_the_transcript_printable() {
    let mut d = driver(&format!(
        "user q\nevent {}\nassistant ok\nend\n",
        serde_json::json!({ "notification": { "message": "done\u{1b}[2J\u{7}" } })
    ));
    d.advance(2);
    let (kind, text) = last(&d);
    assert_eq!(kind, CellKind::Warning);
    assert_eq!(text, "done\u{FFFD}[2J\u{FFFD}");
}

const SWITCHED: &str =
    "Switched GLM-5.3-Flash-Nice to Chat Completions: the Metask gateway now offers it only there.";

#[test]
fn a_route_switch_the_kernel_reports_when_the_turn_ends_is_shown_once() {
    let mut d = driver("user q\nassistant ok\nend\nuser r\nassistant again\nend\n");
    d.advance(2);
    d.kernel.route_notices.push(format!("{SWITCHED}\u{1b}]0;x"));
    d.advance(1);
    assert!(!d.state.is_generating());
    let shown: Vec<_> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::Warning)
        .map(|c| c.text.clone())
        .collect();
    assert_eq!(shown, [format!("{SWITCHED}\u{FFFD}]0;x")]);
    d.advance(3);
    let count = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.text.starts_with("Switched "))
        .count();
    assert_eq!(count, 1);
}

#[test]
fn thinking_shows_live_then_collapses_when_the_answer_starts() {
    let mut d = driver("user q\nthink 先想想\nthink \\n再想想\nassistant 答\n");
    d.advance(3);
    match &d.state.phase {
        Phase::Generating(g) => assert_eq!(g.thinking.as_ref().unwrap().text, "先想想\n再想想"),
        Phase::Input => panic!("not generating"),
    }
    let later = d.state.clock + Duration::from_millis(3_400);
    dispatch(&mut d.state, Event::Tick, later);
    d.advance(1);
    let kinds: Vec<_> = d.state.transcript.cells().iter().map(|c| c.kind).collect();
    assert_eq!(
        &kinds[kinds.len() - 2..],
        &[CellKind::Thinking, CellKind::Assistant]
    );
    assert_eq!(
        d.state.transcript.cells()[kinds.len() - 2].text,
        "✻ Thought for 3s"
    );
}

#[test]
fn tool_start_and_result_fill_one_card() {
    let mut d = driver("user q\ntool Bash {\"command\":\"ls\"}\nresult a\\nb\nend\n");
    d.advance(2);
    match &d.state.phase {
        Phase::Generating(g) => assert_eq!(g.current_tool.as_deref(), Some("Bash")),
        Phase::Input => panic!("not generating"),
    }
    assert_eq!(
        view::spinner_line(&d.state).unwrap().to_string(),
        "✻ Thinking · Bash…"
    );
    d.advance(1);
    let cell = d.state.transcript.cells().last().unwrap();
    assert_eq!(cell.kind, CellKind::Tool);
    let outcome = cell.tool.as_ref().unwrap().outcome.as_ref().unwrap();
    assert_eq!(
        (outcome.content.as_str(), outcome.is_error),
        ("a\nb", false)
    );
    let lines = d.state.transcript.plain_lines(80);
    let at = lines
        .iter()
        .position(|l| l == "⏺ Ran 1 shell command")
        .unwrap();
    assert_eq!(lines[at + 1], "  ⎿  $ ls");
}

#[test]
fn a_failed_run_prints_the_error_and_returns_to_input() {
    let mut d = driver("user q\nend failed ProviderTimeout\n");
    d.advance(2);
    assert_eq!(last(&d), (CellKind::Error, "Error: ProviderTimeout".into()));
    assert_eq!(d.state.phase, Phase::Input);
}

#[test]
fn ctrl_c_discards_the_draft_then_exits_on_a_second_press() {
    let mut d = driver("");
    d.event(Event::Paste("draft".into()));
    d.event(ctrl('c'));
    assert_eq!(d.state.composer.text(), "");
    assert!(d.state.history.is_empty());
    assert_eq!(d.state.exit_hint(), Some("Press Ctrl-C again to exit"));
    assert_eq!(
        view::footer_line(&d.state).to_string(),
        " Press Ctrl-C again to exit"
    );
    d.event(ctrl('c'));
    assert!(d.quit);
}

#[test]
fn ctrl_c_presses_too_far_apart_do_not_exit() {
    let mut d = driver("");
    d.event(ctrl('c'));
    let later = d.state.clock + Duration::from_millis(900);
    let fx = dispatch(&mut d.state, Event::Tick, later);
    assert!(fx.contains(&Effect::Redraw));
    assert_eq!(d.state.exit_hint(), None);
    d.event(ctrl('c'));
    assert!(!d.quit);
}

#[test]
fn ctrl_d_on_an_empty_prompt_exits_on_a_second_press() {
    let mut d = driver("");
    d.event(ctrl('d'));
    assert_eq!(d.state.exit_hint(), Some("Press Ctrl-D again to exit"));
    d.event(ctrl('d'));
    assert!(d.quit);
}

#[test]
fn ctrl_c_and_esc_while_generating_abort_the_run() {
    let mut d = driver("user q\nassistant partial\nstream more\n");
    d.advance(2);
    let now = d.state.clock;
    assert_eq!(
        dispatch(&mut d.state, ctrl('c'), now),
        vec![Effect::Abort, Effect::RedrawNow]
    );
    let mut d = driver("user q\nassistant partial\nstream more\n");
    d.advance(2);
    d.event(key(KeyCode::Esc));
    assert_eq!(d.state.phase, Phase::Input);
    assert!(!d.quit);
}

#[test]
fn esc_twice_clears_the_draft_into_history() {
    let mut d = driver("");
    d.event(key(KeyCode::Esc));
    assert_eq!(d.state.above_box_notice(), None);
    d.event(Event::Paste("keep me".into()));
    d.event(key(KeyCode::Esc));
    assert_eq!(d.notice().as_deref(), Some("Esc again to clear"));
    assert_eq!(d.state.composer.text(), "keep me");
    d.event(key(KeyCode::Esc));
    assert_eq!(d.state.composer.text(), "");
    assert_eq!(d.state.history, vec!["keep me".to_string()]);
}

#[test]
fn up_and_down_walk_the_history_and_restore_the_draft() {
    let mut d = driver("");
    for text in ["one", "two"] {
        type_and_submit(&mut d, text);
        d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::new(
            RunOutcome::Completed,
            None,
        ))));
    }
    d.event(Event::Paste("draft".into()));
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), "two");
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), "one");
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), "one");
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), "two");
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), "draft");
}

#[test]
fn up_and_down_move_between_soft_wrapped_rows_before_the_history() {
    let mut d = Driver::new("", 12, 24, Path::new("/work/project"));
    d.state.history = vec!["one".to_string()];
    d.event(Event::Paste("abcdefghijklmno".into()));
    assert_eq!(d.state.composer.cursor_row(10), (1, 2));
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), "abcdefghijklmno");
    assert_eq!(d.state.composer.cursor_row(10), (0, 2));
    assert_eq!(d.state.composer.cursor(), 5);
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), "abcdefghijklmno");
    assert_eq!(d.state.composer.cursor_row(10), (1, 2));
    d.event(key(KeyCode::Up));
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), "one");
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), "abcdefghijklmno");
}

#[test]
fn up_and_down_walk_wrapped_double_width_rows_before_the_history() {
    let wide = "你好世界你好世界你好";
    let mut d = Driver::new("", 12, 24, Path::new("/work/project"));
    d.state.history = vec![wide.to_string(), "two".to_string()];
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), "two");
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), wide);
    assert_eq!(d.state.composer.cursor_row(10), (1, 2));
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), wide);
    assert!(d.state.history_browsing);
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), "two");

    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), wide);
    assert_eq!(d.state.composer.cursor_row(10), (1, 2));
    d.event(key(KeyCode::Left));
    assert!(!d.state.history_browsing);
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), wide);
    assert_eq!(d.state.composer.cursor_row(10), (0, 2));
    assert_eq!(d.state.composer.cursor(), "你好世界".len());
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), wide);
    assert_eq!(d.state.composer.cursor_row(10), (1, 2));
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), "two");
    assert!(d.state.history_browsing);
}

#[test]
fn failed_question_then_model_switch_recalls_model_then_question_without_menu_hijack() {
    let mut d = Driver::new("", 40, 24, Path::new("/work/project"));
    let question = "请输出1000字的美国现代文学的讲解";
    type_and_submit(&mut d, question);
    d.event(Event::Kernel(KernelMsg::Event(
        metacodes_tui::kernel::CoreEvent::ModelError(metacodes_tui::kernel::event::ModelError {
            category: "invalid_request".into(),
            code: Some("model_deprecated".into()),
            message: "当前模型（DeepSeek-V4.1-Flash-1017）已下线".into(),
            retry_after_ms: None,
            retry: None,
            http_status: Some(400),
            request_id: None,
            attempts: None,
            synthetic_message: false,
            elapsed_ms: 0,
        }),
    )));
    let mut end = RunEnd::new(RunOutcome::Failed, Some("model offline".into()));
    end.stop = Some(metacodes_tui::kernel::StopReason::ApiError);
    d.event(Event::Kernel(KernelMsg::RunEnded(end)));
    assert!(!d.state.is_generating());

    type_and_submit(&mut d, "/model");
    assert!(d.state.picker.is_some());
    d.event(key(KeyCode::Esc));
    assert!(d.state.picker.is_none());

    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), "/model");
    assert!(d.state.slash_menu().is_empty());

    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), question);

    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), "/model");
    assert!(d.state.slash_menu().is_empty());
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), "");

    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), "/model");
    assert!(d.state.slash_menu().is_empty());
    d.event(key(KeyCode::Backspace));
    assert_eq!(d.state.composer.text(), "/mode");
    assert!(!d.state.slash_menu().is_empty());
}

#[test]
fn up_up_up_down_across_wrapped_chinese_and_slash_commands_lands_on_second_question() {
    let mut d = Driver::new("", 20, 24, Path::new("/work/project"));
    let q1 = "第一个比较长的中文问题会在窄终端里折成好几行";
    let q2 = "第二个比较长的中文问题也会在窄终端里折成好几行";
    let q3 = "/model";
    d.state.history = vec![q1.to_string(), q2.to_string(), q3.to_string()];

    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), q3);
    assert!(d.state.slash_menu().is_empty());
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), q2);
    assert!(d.state.composer.cursor_row(18).1 >= 2);
    d.event(key(KeyCode::Up));
    assert_eq!(d.state.composer.text(), q1);
    assert!(d.state.composer.cursor_row(18).1 >= 2);

    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), q2);
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), q3);
    d.event(key(KeyCode::Down));
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn messages_typed_during_a_reply_queue_and_run_after_it() {
    let mut d = driver("user q\nassistant a\n");
    d.advance(2);
    let fx = type_and_submit(&mut d, "next one");
    assert_eq!(fx, vec![Effect::Redraw]);
    let queued: Vec<&str> = d.state.queued.iter().map(|q| q.text.as_str()).collect();
    assert_eq!(queued, vec!["next one"]);
    assert!(!d.state.queued[0].sent);
    assert_eq!(d.state.history.last().map(String::as_str), Some("next one"));
    let lines: Vec<String> = view::activity_lines(&d.state, 80)
        .iter()
        .map(|l| l.to_string())
        .collect();
    assert_eq!(lines[1], " ❯ next one");
    assert_eq!(lines[2], "   └ Queued · ctrl+enter to send now");
    d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::new(
        RunOutcome::Completed,
        None,
    ))));
    assert!(d.state.queued.is_empty());
    assert_eq!(last(&d), (CellKind::User, "next one".into()));
    assert_eq!(d.kernel.inputs.last().map(String::as_str), Some("next one"));
}

#[test]
fn ctrl_enter_and_tab_fallback_steer_queued_messages_and_respect_barriers() {
    let ctrl_enter = Event::Key(KeyEvent::new(KeyCode::Enter, KeyModifiers::CONTROL));
    let mut d = driver("user q\nassistant a\nadopt\nassistant b\nend\n");
    d.advance(2);

    d.event(ctrl_enter.clone());
    assert_eq!(d.state.composer.text(), "");

    d.event(Event::Paste("draft".into()));
    d.event(ctrl_enter.clone());
    assert_eq!(d.state.composer.text(), "draft\n");
    assert!(d.state.queued.is_empty());
    d.state.set_draft("");

    type_and_submit(&mut d, "first follow up");
    type_and_submit(&mut d, "second follow up");
    assert_eq!(d.state.queued.len(), 2);
    assert!(d.state.queued.iter().all(|q| !q.sent));
    assert!(d.kernel.submitted.is_empty());
    let lines: Vec<String> = view::activity_lines(&d.state, 80)
        .iter()
        .map(|l| l.to_string())
        .collect();
    assert_eq!(lines[1], " ❯ first follow up");
    assert_eq!(lines[2], "   └ Queued · ctrl+enter to send now");
    assert_eq!(lines[3], " ❯ second follow up");
    assert_eq!(lines[4], "   └ Queued");

    d.event(ctrl_enter.clone());
    assert!(d.state.queued[0].sent);
    assert!(!d.state.queued[1].sent);
    assert_eq!(d.kernel.submitted, vec![(1, "first follow up".to_string())]);
    let lines: Vec<String> = view::activity_lines(&d.state, 80)
        .iter()
        .map(|l| l.to_string())
        .collect();
    assert_eq!(lines[1], " ❯ first follow up");
    assert_eq!(lines[2], "   └ Sending next turn…");
    assert_eq!(lines[3], " ❯ second follow up");
    assert_eq!(lines[4], "   └ Queued · ctrl+enter to send now");

    let narrow: Vec<String> = view::activity_lines(&d.state, 20)
        .iter()
        .map(|l| l.to_string())
        .collect();
    assert!(
        narrow
            .iter()
            .all(|l| unicode_width::UnicodeWidthStr::width(l.as_str()) <= 20)
    );

    d.event(ctrl_enter.clone());
    assert!(d.state.queued.iter().all(|q| q.sent));
    assert_eq!(
        d.kernel.submitted,
        vec![
            (1, "first follow up".to_string()),
            (2, "second follow up".to_string()),
        ]
    );

    d.advance(1);
    assert!(d.state.queued.is_empty());
    assert_eq!(last(&d), (CellKind::User, "second follow up".into()));
    assert_eq!(
        d.state.history,
        vec![
            "q".to_string(),
            "first follow up".to_string(),
            "second follow up".to_string(),
        ]
    );

    let mut d = driver("user q\nassistant a\nend\n");
    d.advance(2);
    d.state.ctrl_enter_works = false;
    type_and_submit(&mut d, "via tab");
    type_and_submit(&mut d, "via ctrl enter anyway");
    let lines: Vec<String> = view::activity_lines(&d.state, 80)
        .iter()
        .map(|l| l.to_string())
        .collect();
    assert_eq!(lines[1], " ❯ via tab");
    assert_eq!(lines[2], "   └ Queued · tab to send now");
    assert_eq!(lines[3], " ❯ via ctrl enter anyway");
    assert_eq!(lines[4], "   └ Queued");
    d.event(key(KeyCode::Tab));
    assert!(d.state.queued[0].sent);
    assert!(!d.state.queued[1].sent);
    assert_eq!(d.kernel.submitted, vec![(1, "via tab".to_string())]);
    d.event(ctrl_enter.clone());
    assert!(d.state.queued[1].sent);
    assert_eq!(
        d.kernel.submitted,
        vec![
            (1, "via tab".to_string()),
            (2, "via ctrl enter anyway".to_string()),
        ]
    );

    let mut d = driver("user q\nassistant a\nend\n");
    d.advance(2);
    type_and_submit(&mut d, "a");
    type_and_submit(&mut d, "b");
    d.advance(1);
    assert!(d.state.queued.is_empty());
    assert_eq!(d.kernel.inputs.last().map(String::as_str), Some("a\n\nb"));
    assert_eq!(
        d.state.history,
        vec!["q".to_string(), "a".to_string(), "b".to_string()]
    );

    let mut d = driver("user q\nassistant a\nend\n");
    d.advance(2);
    type_and_submit(&mut d, "/compact");
    type_and_submit(&mut d, "after compact");
    let lines: Vec<String> = view::activity_lines(&d.state, 80)
        .iter()
        .map(|l| l.to_string())
        .collect();
    assert!(lines.contains(&" ⏳ /compact".to_string()), "{lines:#?}");
    assert!(
        lines.contains(&" ❯ after compact".to_string()),
        "{lines:#?}"
    );
    assert!(lines.contains(&"   └ Queued".to_string()), "{lines:#?}");
    assert!(
        !lines.iter().any(|l| l.contains("to send now")),
        "{lines:#?}"
    );
    d.event(ctrl_enter);
    assert_eq!(d.state.composer.text(), "");
    assert!(d.kernel.submitted.is_empty());
}

#[test]
fn replay_seeds_history_only_when_empty() {
    use metacodes_tui::kernel::event::SavedBlock;
    use metacodes_tui::kernel::event::SavedMessage;

    let msg = |index: usize, role: &str, text: &str| SavedMessage {
        index,
        role: role.into(),
        origin: "participant".into(),
        blocks: vec![SavedBlock {
            kind: "text".into(),
            text: text.into(),
            ..SavedBlock::default()
        }],
    };
    let saved = vec![
        msg(0, "user", "resumed first"),
        msg(1, "assistant", "ok"),
        msg(2, "user", "resumed second"),
    ];

    let mut fresh = driver("");
    metacodes_tui::app::replay(&mut fresh.state, &saved);
    assert_eq!(fresh.state.history, vec!["resumed first", "resumed second"]);

    let mut existing = driver("");
    existing.state.history = vec!["existing entry".into()];
    metacodes_tui::app::replay(&mut existing.state, &saved);
    assert_eq!(existing.state.history, vec!["existing entry"]);
}

fn footer_left(d: &Driver) -> String {
    let raw = view::footer_line(&d.state).to_string();
    match raw.strip_prefix("  ") {
        Some(rest) => format!("  {}", rest.split("  ").next().unwrap_or(rest)),
        None => raw.split("  ").next().unwrap_or(&raw).to_string(),
    }
}

#[test]
fn footer_follows_the_phase_and_the_draft() {
    let mut d = driver("user q\nassistant a\n");
    assert_eq!(footer_left(&d), " ? for shortcuts");
    d.event(Event::Paste("a\nb".into()));
    assert_eq!(footer_left(&d), "  \\ + ⏎ for newline");
    d.state.newline.handed = Newline::parse("ctrl-j:restart-terminal");
    assert_eq!(footer_left(&d), "  ctrl + j for newline");
    d.state.newline.handed = Newline::parse("backslash:setup-available");
    assert_eq!(footer_left(&d), "  \\ + ⏎ for newline");
    d.state.newline.handed = Newline::parse("shift-enter");
    assert_eq!(footer_left(&d), "  shift + ⏎ for newline");
    d.state.newline.handed = Newline::parse("ctrl-j");
    d.state.newline.shift_enter_works = true;
    assert_eq!(footer_left(&d), "  shift + ⏎ for newline");
    d.event(ctrl('c'));
    d.event(Event::Paste("x".into()));
    assert_eq!(footer_left(&d), "  ");
    d.advance(1);
    assert_eq!(footer_left(&d), " esc to interrupt");
    d.state.info.permission_mode = "accept_edits".into();
    assert_eq!(
        footer_left(&d),
        " ⏵⏵ accept edits on (shift+tab to cycle) · esc to interrupt"
    );
}

fn shift(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::SHIFT))
}

#[test]
fn the_line_above_the_box_names_the_newline_key_until_the_first_message() {
    let notice_for = |handed: &str, width: u16| {
        let mut d = Driver::new("", width, 24, Path::new("/work/project"));
        d.state.newline.handed = Newline::parse(handed);
        d.notice()
    };
    let wide = |handed: &str| notice_for(handed, 100);
    assert_eq!(
        wide("ctrl-j:setup-available").as_deref(),
        Some("ctrl + j for newline · /terminal-setup makes shift + ⏎ work here")
    );
    assert_eq!(
        wide("ctrl-j:restart-terminal").as_deref(),
        Some("ctrl + j for newline · shift + ⏎ works after you quit Terminal (⌘Q) and reopen it")
    );
    assert_eq!(
        wide("backslash:vscode-remote").as_deref(),
        Some(
            "\\ + ⏎ for newline · shift + ⏎ needs a key binding on your local machine: /terminal-setup"
        )
    );
    assert_eq!(
        wide("ctrl-j:tmux").as_deref(),
        Some("ctrl + j for newline · shift + ⏎ needs \"set -s extended-keys on\" in tmux")
    );
    assert_eq!(
        wide("backslash:setup-available").as_deref(),
        Some("\\ + ⏎ for newline · /terminal-setup makes shift + ⏎ work here")
    );
    assert_eq!(wide("ctrl-j").as_deref(), Some("ctrl + j for newline"));
    assert_eq!(wide("backslash").as_deref(), Some("\\ + ⏎ for newline"));
    assert_eq!(wide("shift-enter"), None);
    assert_eq!(wide("no-such-key"), None);
    assert_eq!(
        notice_for("ctrl-j:restart-terminal", 80).as_deref(),
        Some("ctrl + j for newline · quit Terminal (⌘Q) and reopen it for shift + ⏎")
    );
    assert_eq!(
        notice_for("backslash:vscode-remote", 80).as_deref(),
        Some("\\ + ⏎ for newline · shift + ⏎ needs a local key binding: /terminal-setup")
    );
    assert_eq!(
        notice_for("ctrl-j:setup-available", 40).as_deref(),
        Some("ctrl + j for newline")
    );

    let mut d = driver("");
    assert_eq!(d.notice(), None);
    d.state.newline.handed = Newline::parse("ctrl-j:tmux");
    assert!(d.notice().is_some());
    d.event(Event::Paste("hello".into()));
    assert!(d.notice().is_some(), "typing keeps the line");
    d.event(key(KeyCode::Enter));
    assert_eq!(last(&d), (CellKind::User, "hello".into()));
    assert_eq!(d.notice(), None, "gone with the first message");
    d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::new(
        RunOutcome::Completed,
        None,
    ))));
    assert!(!d.state.is_generating());
    assert_eq!(d.notice(), None, "and it stays gone");
}

#[test]
fn a_shift_enter_that_arrives_proves_shift_enter_works() {
    let mut d = driver("");
    d.state.newline.handed = Newline::parse("ctrl-j:tmux");
    d.event(Event::Paste("a".into()));
    d.event(Event::Key(KeyEvent::new(KeyCode::Enter, KeyModifiers::ALT)));
    assert_eq!(d.state.composer.text(), "a\n");
    assert_eq!(footer_left(&d), "  ctrl + j for newline");
    assert!(d.notice().is_some());
    d.event(Event::Key(KeyEvent::new_with_kind(
        KeyCode::Enter,
        KeyModifiers::SHIFT,
        crossterm::event::KeyEventKind::Release,
    )));
    assert_eq!(
        footer_left(&d),
        "  ctrl + j for newline",
        "a release is not a key press"
    );
    d.event(shift(KeyCode::Enter));
    assert_eq!(d.state.composer.text(), "a\n\n");
    assert!(!d.state.is_generating());
    assert_eq!(footer_left(&d), "  shift + ⏎ for newline");
    assert_eq!(d.notice(), None);
}

#[test]
fn spinner_shows_time_and_tokens_after_two_seconds() {
    let mut d = driver("user q\nusage 10 1234\n");
    d.advance(2);
    assert_eq!(
        view::spinner_line(&d.state).unwrap().to_string(),
        "✻ Thinking…"
    );
    let later = d.state.clock + Duration::from_millis(2_100);
    dispatch(&mut d.state, Event::Tick, later);
    assert_eq!(
        view::spinner_line(&d.state).unwrap().to_string(),
        "✺ Thinking… (2s · ↓ 1.2K tokens)"
    );
}

#[test]
fn slash_commands_run_from_the_registry() {
    let mut d = driver("user q\nusage 100 20\nend\n");
    d.advance(3);
    type_and_submit(&mut d, "/permissions");
    let cells = d.state.transcript.cells();
    assert_eq!(cells[cells.len() - 2].text, "/permissions");
    assert_eq!(cells[cells.len() - 1].kind, CellKind::CommandResult);
    assert!(d.kernel.inputs.iter().all(|i| i != "/permissions"));
    assert!(!d.state.is_generating());

    let fx = type_and_submit(&mut d, "/exit now");
    assert_eq!(fx, vec![Effect::Redraw]);
    assert_eq!(
        last(&d),
        (CellKind::CommandResult, "/exit takes no arguments".into())
    );

    let fx = type_and_submit(&mut d, "/nope");
    assert_eq!(
        fx,
        vec![Effect::RunInput("/nope".into()), Effect::RedrawNow]
    );
    assert_eq!(
        last(&d),
        (
            CellKind::WarnMark,
            "/nope is not a registered command or skill, so it was sent as a message. Did you mean /mode?".into()
        )
    );
    d.apply_effects(fx);
    d.event(Event::Tick);
    assert!(!d.state.is_generating());

    let fx = type_and_submit(&mut d, "/clear");
    assert_eq!(fx, vec![Effect::NewSession]);
    assert_eq!(last(&d), (CellKind::User, "/clear".into()));
    assert!(d.state.transcript.cells().len() > 2);
    let now = d.state.clock;
    let fx = dispatch(&mut d.state, Event::SessionCleared(Ok(())), now);
    assert_eq!(fx, vec![Effect::ClearAndRedraw]);
    let kinds: Vec<_> = d.state.transcript.cells().iter().map(|c| c.kind).collect();
    assert_eq!(kinds, vec![CellKind::Banner, CellKind::User]);

    let fx = type_and_submit(&mut d, "exit");
    assert_eq!(fx, vec![Effect::Quit]);
    assert_eq!(last(&d), (CellKind::CommandResult, "Goodbye!".into()));
    assert_eq!(d.state.history.last().map(String::as_str), Some("exit"));
}

#[test]
fn a_lone_slash_and_enter_pick_the_first_menu_entry() {
    let mut d = driver("");
    let fx = type_and_submit(&mut d, "/");
    assert_eq!(fx, vec![Effect::Redraw]);
    assert_eq!(d.state.composer.text(), "/add-dir ");
}

fn permission_driver(step: &str) -> Driver {
    let mut d = driver(&format!("user q\n{step}\nresult ok\nend\n"));
    d.advance(2);
    assert!(
        matches!(d.state.dialog, Some(Dialog::Permission(_))),
        "{:?}",
        d.state.dialog
    );
    d
}

#[test]
fn permission_dialog_answers_with_the_request_identity() {
    let mut d = permission_driver("permission Bash {\"command\":\"ls\"}");
    let Some(Dialog::Permission(p)) = &d.state.dialog else {
        unreachable!()
    };
    let keys: Vec<char> = p.options.iter().map(|o| o.key).collect();
    assert_eq!(keys, vec!['y', 'n', 'd']);
    assert_eq!(p.selected, 0);
    assert_eq!(
        p.label(PermissionChoice::DenySession),
        "No, and deny Bash for the rest of this session"
    );
    let request_id = p.request.request_id.clone();
    let now = d.state.clock;
    let fx = dispatch(&mut d.state, key(KeyCode::Char('y')), now);
    assert_eq!(
        fx,
        vec![
            Effect::Answer(UiResponse::Permission {
                choice: PermissionChoice::AllowOnce,
                request_id,
                policy_generation: 1,
                rule_id: None,
            }),
            Effect::Redraw
        ]
    );
    assert!(d.state.dialog.is_none());
}

#[test]
fn permission_dialog_defaults_to_no_for_hard_to_undo_calls_and_esc_denies() {
    let mut d = permission_driver("permission-hard Bash {\"command\":\"rm -rf /\"}");
    let Some(Dialog::Permission(p)) = &d.state.dialog else {
        unreachable!()
    };
    assert_eq!(p.options[p.selected].choice, PermissionChoice::DenyOnce);
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Esc));
    assert!(matches!(
        d.kernel.answers.last(),
        Some(UiResponse::Permission {
            choice: PermissionChoice::DenyOnce,
            ..
        })
    ));
    assert!(d.state.dialog.is_none());
    d.advance(2);
    assert!(!d.state.is_generating());
}

#[test]
fn a_credential_write_offers_no_always_allow_and_says_why() {
    let mut d = permission_driver(
        "permission-credential Bash {\"command\":\"security find-generic-password -s x -w > pw.txt\"}",
    );
    let Some(Dialog::Permission(p)) = &d.state.dialog else {
        unreachable!()
    };
    assert!(
        p.options
            .iter()
            .all(|o| o.choice != PermissionChoice::AllowSession)
    );
    assert_eq!(p.options[p.selected].choice, PermissionChoice::DenyOnce);
    assert_eq!(
        p.reason_text(),
        Some("Writes a stored password to a file or exports a keychain, so it asks in every mode.")
    );
    d.event(key(KeyCode::Esc));
    assert!(matches!(
        d.kernel.answers.last(),
        Some(UiResponse::Permission {
            choice: PermissionChoice::DenyOnce,
            ..
        })
    ));
}

#[test]
fn ctrl_c_in_a_dialog_denies_and_interrupts() {
    let mut d = permission_driver("permission Bash {}");
    d.event(ctrl('c'));
    assert!(d.state.dialog.is_none());
    assert_eq!(d.state.phase, Phase::Input);
}

const ASK: &str = r#"ask [{"question":"Which color?","header":"Color","multi":false,"options":[{"label":"Red","description":"a warm color","preview":""},{"label":"Green","description":"","preview":""}]},{"question":"Which sizes?","header":"Size","multi":true,"options":[{"label":"S","description":"","preview":""},{"label":"M","description":"","preview":""},{"label":"L","description":"","preview":""}]}]"#;

#[test]
fn ask_dialog_walks_the_questions_and_answers_all_at_once() {
    let mut d = driver(&format!("user q\n{ASK}\nend\n"));
    d.advance(2);
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Enter));
    let Some(Dialog::Ask(a)) = &d.state.dialog else {
        panic!("dialog closed early")
    };
    assert_eq!(a.view, 1);
    d.event(key(KeyCode::Char(' ')));
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Down));
    d.event(key(KeyCode::Char(' ')));
    d.event(key(KeyCode::Enter));
    let Some(Dialog::Ask(a)) = &d.state.dialog else {
        panic!("the submit page did not show")
    };
    assert!(a.on_submit());
    d.event(key(KeyCode::Enter));
    assert_eq!(
        d.kernel.answers.last(),
        Some(&UiResponse::Answers(vec![
            vec!["Green".into()],
            vec!["S".into(), "L".into()]
        ]))
    );
    d.advance(1);
    assert!(!d.state.is_generating());
}

#[test]
fn ask_dialog_offers_free_text_and_chat() {
    let one = r#"ask [{"question":"Q?","header":"H","multi":false,"options":[{"label":"A","description":"","preview":""}]}]"#;
    let mut d = driver(&format!("user q\n{one}\n{one}\nend\n"));
    d.advance(2);
    d.event(key(KeyCode::Char('2')));
    for ch in "自由".chars() {
        d.event(key(KeyCode::Char(ch)));
    }
    d.event(key(KeyCode::Enter));
    assert_eq!(
        d.kernel.answers.last(),
        Some(&UiResponse::Answers(vec![vec!["自由".into()]]))
    );
    d.advance(1);
    d.event(key(KeyCode::Char('3')));
    assert!(d.state.dialog.is_some());
    d.event(key(KeyCode::Enter));
    assert_eq!(
        d.kernel.answers.last(),
        Some(&UiResponse::Answers(vec![vec![ASK_CHAT_SENTINEL.into()]]))
    );
}

#[test]
fn ctrl_l_and_debug_keys_map_to_effects() {
    let mut d = driver("");
    let now = d.state.clock;
    assert_eq!(
        dispatch(&mut d.state, ctrl('l'), now),
        vec![Effect::ClearAndRedraw]
    );
    assert_eq!(
        dispatch(&mut d.state, key(KeyCode::F(12)), now),
        vec![Effect::KernelAdvance, Effect::Redraw]
    );
    d.state.debug_keys = false;
    assert_ne!(
        dispatch(&mut d.state, key(KeyCode::F(12)), now),
        vec![Effect::KernelAdvance, Effect::Redraw]
    );
}

#[test]
fn an_output_limit_the_server_refuses_is_reported_in_its_words() {
    let words = "max_tokens: 999999 > 64000, which is the maximum allowed number of output tokens";
    let mut d = driver("");
    d.event(Event::Kernel(KernelMsg::Event(
        CoreEvent::decode(&format!(
            r#"{{"model_error":{{"category":"invalid_request","message":"{words}"}}}}"#
        ))
        .unwrap(),
    )));
    d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
        StopReason::ApiError,
        1,
        0,
    ))));
    let cells = d.state.transcript.cells();
    assert!(
        cells
            .iter()
            .any(|cell| cell.kind == CellKind::Error && cell.text.contains(words))
    );
}

#[test]
fn model_errors_and_script_notices_become_cells() {
    let mut d = driver("");
    d.event(Event::Kernel(KernelMsg::Event(
        CoreEvent::decode(
            r#"{"model_error":{"category":"rate_limit","message":"Too many requests"}}"#,
        )
        .unwrap(),
    )));
    assert_eq!(last(&d).0, CellKind::Banner);
    d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
        StopReason::ApiError,
        1,
        0,
    ))));
    let cells = d.state.transcript.cells();
    let notice = &cells[cells.len() - 2];
    assert_eq!(
        (notice.kind, notice.text.as_str()),
        (
            CellKind::Error,
            "API request failed; the turn stopped.\n  Too many requests\nRetry with /retry, or switch models or compact the context first."
        )
    );
    assert_eq!(last(&d).1, metacodes_tui::app::feedback::ASK_ERROR_SESSION);
}

#[test]
fn the_spinner_verb_comes_from_the_clock_each_turn_like_zig() {
    use metacodes_tui::app::verb_at;
    assert_eq!(verb_at(0), verb_at(0x1_0000));
    assert_eq!(verb_at(3), verb_at(0x5_0003));
    assert_ne!(verb_at(0), verb_at(1));
    assert_eq!(verb_at(50), verb_at(0));
}

#[test]
fn the_live_thinking_row_needs_twelve_columns() {
    let shown = |cols: u16| {
        let mut d = Driver::new(
            "user q\nthink ab\nassistant x\n",
            cols,
            24,
            Path::new("/work/project"),
        );
        d.advance(2);
        assert!(matches!(d.state.phase, Phase::Generating(_)));
        d.rows().iter().any(|r| r.starts_with("✻ ab"))
    };
    assert!(shown(12));
    assert!(!shown(11));
    for cols in 1..4 {
        assert!(!shown(cols));
    }
}

fn spinner_text(d: &Driver) -> String {
    view::spinner_line(&d.state)
        .map(|line| line.spans.iter().map(|s| s.content.to_string()).collect())
        .unwrap_or_default()
}

fn run_state(phase: &str, waiting_for: Option<&str>) -> Event {
    let body = serde_json::json!({"run_state": {
        "run_id": 1, "transition_seq": 1, "phase": phase, "turn": 0, "tool_calls": 0,
        "waiting_for": waiting_for,
    }});
    Event::Kernel(KernelMsg::Event(
        CoreEvent::decode(&body.to_string()).unwrap(),
    ))
}

#[test]
fn the_spinner_says_what_a_reply_waits_for_before_its_first_request_like_zig() {
    let mut d = driver("user q\nassistant a\nend\n");
    d.advance(2);
    assert!(d.state.is_generating());
    let verb = spinner_text(&d);
    d.event(Event::Kernel(KernelMsg::McpWait(true)));
    assert!(
        spinner_text(&d).contains("Connecting to MCP servers…"),
        "{}",
        spinner_text(&d)
    );
    d.event(run_state("starting", None));
    assert!(spinner_text(&d).contains("Connecting to MCP servers…"));
    d.event(Event::Kernel(KernelMsg::McpWait(false)));
    assert_eq!(spinner_text(&d), verb);
    d.event(run_state("waiting", Some("knowledge_graph")));
    assert!(
        spinner_text(&d).contains("Starting TinyKG…"),
        "{}",
        spinner_text(&d)
    );
    d.event(Event::Kernel(KernelMsg::McpWait(false)));
    assert!(spinner_text(&d).contains("Starting TinyKG…"));
    d.event(run_state("requesting", None));
    assert_eq!(spinner_text(&d), verb);
    d.event(Event::Kernel(KernelMsg::Warning(
        "MCP servers were not checked for changes: Refused".into(),
    )));
    assert_eq!(
        last(&d),
        (
            CellKind::Warning,
            "MCP servers were not checked for changes: Refused".into()
        )
    );
}

#[test]
fn lean_wait_shows_single_line_prompt_clears_on_done_and_esc_aborts() {
    let mut d = driver("user q\nassistant a\nend\n");
    d.advance(2);
    assert!(d.state.is_generating());
    let verb = spinner_text(&d);
    assert!(!verb.contains("Preparing the Lean component…"));

    d.event(Event::Kernel(KernelMsg::LeanWait(true)));
    let waiting = spinner_text(&d);
    assert!(
        waiting.contains("Preparing the Lean component…"),
        "{waiting}"
    );
    assert!(!waiting.contains('\n'), "{waiting}");

    d.event(Event::Kernel(KernelMsg::McpWait(false)));
    assert!(spinner_text(&d).contains("Preparing the Lean component…"));

    d.event(Event::Kernel(KernelMsg::LeanWait(false)));
    assert_eq!(spinner_text(&d), verb);

    d.event(Event::Kernel(KernelMsg::LeanWait(true)));
    assert!(spinner_text(&d).contains("Preparing the Lean component…"));
    d.event(key(KeyCode::Esc));
    assert!(!d.state.is_generating());
    assert_eq!(d.state.phase, Phase::Input);
    assert!(!d.quit);
}
