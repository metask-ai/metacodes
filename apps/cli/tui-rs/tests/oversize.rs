mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::Queued;
use metacodes_tui::app::oversize;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::StopReason;
use metacodes_tui::kernel::event::SavedMessage;
use metacodes_tui::transcript::CellKind;

fn driver() -> Driver {
    Driver::new("", 80, 24, Path::new("/work/project"))
}

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn cells(d: &Driver) -> Vec<(CellKind, String)> {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| (c.kind, c.text.clone()))
        .collect()
}

fn left_out(d: &mut Driver, code: &str, message: &str) {
    let event = serde_json::json!({
        "model_error": {"category": "context_window", "code": code, "message": message}
    });
    d.event(Event::Kernel(KernelMsg::Event(
        CoreEvent::decode(&event.to_string()).unwrap(),
    )));
    d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
        StopReason::ApiError,
        0,
        0,
    ))));
}

const TOO_LARGE: &str = "The message is about 402K tokens; this model takes at most 150K tokens for a message in one request (context window 200K). It was not sent and is not part of the conversation.";

#[test]
fn a_message_left_out_for_its_size_goes_back_to_the_input_box_without_retry_advice() {
    let mut d = driver();
    d.state.run_draft = Some("[Pasted text #1 +0 lines] please summarize".into());
    left_out(&mut d, oversize::MESSAGE_TOO_LARGE, TOO_LARGE);
    assert_eq!(
        d.state.composer.text(),
        "[Pasted text #1 +0 lines] please summarize"
    );
    assert_eq!(d.state.run_draft, None);
    let shown = cells(&d);
    let notice = shown
        .iter()
        .find(|(_, t)| t.starts_with("Not sent:"))
        .expect("notice");
    assert_eq!(notice.0, CellKind::Error);
    assert_eq!(
        notice.1,
        format!("Not sent: {TOO_LARGE}\n{}", oversize::MESSAGE_NEXT)
    );
    assert!(
        shown.iter().all(|(_, t)| !t.contains("/retry")),
        "{shown:?}"
    );
    assert!(
        shown
            .iter()
            .all(|(_, t)| t != metacodes_tui::app::feedback::ASK_ERROR_SESSION),
        "{shown:?}"
    );
}

#[test]
fn a_session_stuck_on_an_earlier_message_points_to_rewind_and_clear_and_keeps_the_new_text() {
    let mut d = driver();
    d.state.run_draft = Some("next one".into());
    let message = "An earlier message (position 3) that got no answer is about 402K tokens; this model takes at most 150K tokens for a message in one request (context window 200K). Nothing can be sent until that message is removed; the new message was not sent and is not part of the conversation.";
    left_out(&mut d, oversize::PENDING_TOO_LARGE, message);
    assert_eq!(d.state.composer.text(), "next one");
    let shown = cells(&d);
    let notice = shown
        .iter()
        .find(|(_, t)| t.starts_with("Not sent:"))
        .expect("notice");
    assert!(notice.1.contains("/rewind"), "{}", notice.1);
    assert!(notice.1.contains("/clear"), "{}", notice.1);
    assert!(!notice.1.contains("/retry"), "{}", notice.1);
    assert!(!notice.1.contains("/compact"), "{}", notice.1);
}

#[test]
fn another_context_window_stop_keeps_its_usual_notice_and_leaves_the_draft_alone() {
    let mut d = driver();
    d.state.run_draft = Some("sent".into());
    left_out(&mut d, "context_length_exceeded", "prompt is too long");
    assert_eq!(d.state.composer.text(), "");
    assert!(
        cells(&d)
            .iter()
            .any(|(_, t)| t.starts_with("API request failed; the turn stopped.")),
        "{:?}",
        cells(&d)
    );
}

#[test]
fn a_follow_up_refused_for_its_size_leaves_the_queue_and_goes_back_to_the_input_box() {
    let mut d = driver();
    d.state.queued.push(Queued {
        local: 7,
        text: "a long follow-up".into(),
        sent: true,
        input_id: None,
    });
    let detail = "The input is about 90K tokens and the inputs still waiting before it about 0; this Run takes at most 60K tokens of input in one request. It was not accepted.";
    d.event(oversize::submitted(
        7,
        Err(format!("ResourceLimit: {detail}")),
    ));
    assert!(d.state.queued.is_empty());
    assert_eq!(d.state.composer.text(), "a long follow-up");
    let shown = cells(&d);
    assert_eq!(
        shown.last().unwrap(),
        &(
            CellKind::Error,
            format!("Not sent: {detail}\n{}", oversize::INPUT_NEXT)
        )
    );
}

#[test]
fn a_follow_up_refused_for_another_reason_stays_queued() {
    let mut d = driver();
    d.state.queued.push(Queued {
        local: 8,
        text: "later".into(),
        sent: true,
        input_id: None,
    });
    d.event(oversize::submitted(8, Err("TooLate".into())));
    assert_eq!(d.state.queued.len(), 1);
    assert!(!d.state.queued[0].sent);
    assert_eq!(d.state.composer.text(), "");
}

fn history(json: serde_json::Value) -> Vec<SavedMessage> {
    serde_json::from_value(json).unwrap()
}

#[test]
fn rewind_removes_the_messages_after_the_last_answer_and_puts_their_text_back() {
    let mut d = driver();
    d.kernel.history = history(serde_json::json!([
        {"index": 0, "role": "user", "origin": "participant", "blocks": [{"type": "text", "text": "hello"}]},
        {"index": 1, "role": "assistant", "origin": "participant", "blocks": [{"type": "text", "text": "hi"}]},
        {"index": 2, "role": "user", "origin": "participant", "blocks": [{"type": "text", "text": "big one"}]},
        {"index": 3, "role": "user", "origin": "participant", "blocks": [{"type": "text", "text": "second"}]}
    ]));
    send(&mut d, "/rewind");
    assert!(
        d.kernel.calls.contains(&Call::Rewind(3)),
        "{:?}",
        d.kernel.calls
    );
    assert_eq!(d.kernel.history.len(), 2);
    assert_eq!(d.state.composer.text(), "big one\n\nsecond");
    assert_eq!(
        cells(&d).last().unwrap().1,
        "Removed your last 2 messages, which got no answer; the text is back in the input box."
    );
}

#[test]
fn rewind_with_every_message_answered_changes_nothing() {
    let mut d = driver();
    d.kernel.history = history(serde_json::json!([
        {"index": 0, "role": "user", "origin": "participant", "blocks": [{"type": "text", "text": "hello"}]},
        {"index": 1, "role": "assistant", "origin": "participant", "blocks": [{"type": "text", "text": "hi"}]}
    ]));
    send(&mut d, "/rewind");
    assert!(!d.kernel.calls.iter().any(|c| matches!(c, Call::Rewind(_))));
    assert_eq!(d.kernel.history.len(), 2);
    assert_eq!(cells(&d).last().unwrap().1, oversize::NOTHING_TO_REWIND);
    assert_eq!(d.state.composer.text(), "");
}

#[test]
fn rewind_puts_a_large_text_back_as_a_paste_placeholder() {
    let root = tempfile::tempdir().unwrap();
    let mut d = driver();
    d.state.state_root = Some(root.path().to_path_buf());
    let big = "x".repeat(64 * 1024);
    d.kernel.history = history(serde_json::json!([
        {"index": 0, "role": "user", "origin": "participant", "blocks": [{"type": "text", "text": big}]}
    ]));
    send(&mut d, "/rewind");
    assert!(d.kernel.history.is_empty());
    let draft = d.state.composer.text().to_string();
    assert!(draft.starts_with("[Pasted text #"), "{draft}");
    let id = metacodes_tui::composer::paste::placeholder_id(&draft).unwrap();
    assert!(d.state.session_pastes.contains(&id));
    assert_eq!(
        metacodes_tui::composer::paste::load(root.path(), id).unwrap(),
        big
    );
}

#[test]
fn a_model_error_with_zero_attempts_and_no_http_status_decodes() {
    let event = CoreEvent::decode(
        r#"{"model_error":{"run_id":2,"category":"context_window","code":"message_exceeds_context_window","message":"m","http_status":null,"retry":"not_retryable","attempts":0,"truncated":false}}"#,
    )
    .unwrap();
    let CoreEvent::ModelError(error) = event else {
        panic!("{event:?}")
    };
    assert_eq!(error.attempts, Some(0));
    assert_eq!(error.http_status, None);
    assert_eq!(
        oversize::LeftOut::of(error.code.as_deref()),
        Some(oversize::LeftOut::Message)
    );
}
