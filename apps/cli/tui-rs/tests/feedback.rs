mod common;

use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::feedback;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::StopReason;
use metacodes_tui::transcript::CellKind;

const EXPORTED: &str = r#"{"session_id":"019abc","dest_dir":"/d","total_bytes":3000,"files":[{"name":"transcript.jsonl","bytes":2048,"masked_lines":2},{"name":"meta.json","bytes":952,"masked_lines":0}]}"#;

fn driver() -> (Driver, tempfile::TempDir) {
    let mut d = Driver::new("", 100, 30, Path::new("/work/project"));
    let root = tempfile::tempdir().unwrap();
    d.kernel.state_root = Some(root.path().to_path_buf());
    d.state.feedback.prompt = true;
    (d, root)
}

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

fn reply(d: &mut Driver, json: &str) {
    d.kernel.feedback_replies.push_back(Ok(json.to_string()));
}

fn call(d: &Driver, index: usize) -> (Vec<String>, bool) {
    d.kernel.feedback_calls[index].clone()
}

fn value_of(args: &[String], flag: &str) -> Option<String> {
    args.iter()
        .position(|a| a == flag)
        .map(|i| args[i + 1].clone())
}

fn api_error(d: &mut Driver, model_error: &str) {
    d.event(Event::Kernel(KernelMsg::Event(
        CoreEvent::decode(&format!(r#"{{"model_error":{model_error}}}"#)).unwrap(),
    )));
    d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
        StopReason::ApiError,
        1,
        0,
    ))));
}

#[test]
fn feedback_without_the_session_sends_only_the_text() {
    let (mut d, _root) = driver();
    send(&mut d, "/feedback the menu is slow");
    assert_eq!(last(&d).1, feedback::ASK_ATTACH);
    reply(
        &mut d,
        r#"{"key":"0123456789abcdef0123456789abcdef","outcome":"accepted","id":"FB-1"}"#,
    );
    send(&mut d, "n");
    let (args, wait) = call(&d, 0);
    assert!(wait);
    assert_eq!(&args[..4], ["feedback", "send", "--kind", "suggestion"]);
    assert_eq!(
        value_of(&args, "--description").as_deref(),
        Some("the menu is slow")
    );
    assert_eq!(value_of(&args, "--files"), None);
    assert_eq!(value_of(&args, "--session-id"), None);
    assert!(d.kernel.exports.is_empty());
    assert_eq!(
        last(&d),
        (CellKind::CommandResult, "Thanks! Sent as FB-1.".into())
    );
    assert!(!feedback::active(&d.state));
}

#[test]
fn feedback_asks_for_its_text_when_none_is_given() {
    let (mut d, _root) = driver();
    send(&mut d, "/feedback");
    assert_eq!(last(&d).1, feedback::ASK_SUGGESTION);
    send(&mut d, "add dark mode");
    assert_eq!(last(&d).1, feedback::ASK_ATTACH);
    send(&mut d, "/cancel");
    assert_eq!(last(&d), (CellKind::ResultDim, feedback::CANCELLED.into()));
    assert!(d.kernel.feedback_calls.is_empty());
    assert!(d.kernel.inputs.is_empty());
}

#[test]
fn bug_with_the_session_previews_then_uploads_what_was_previewed() {
    let (mut d, root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    send(&mut d, "/bug");
    assert_eq!(last(&d).1, feedback::ASK_BUG);
    send(&mut d, "it deleted the wrong file");
    assert_eq!(last(&d).1, feedback::ASK_ATTACH);
    send(&mut d, "y");
    let staged = d.kernel.exports[0].clone();
    assert!(staged.starts_with(root.path().join("feedback").join("drafts")));
    assert!(staged.is_dir());
    assert!(d.kernel.feedback_calls.is_empty());
    assert_eq!(
        last(&d).1,
        format!(
            "These files will be uploaded to https://support.metask-ai.com, with the secrets found masked:\n  transcript.jsonl  2.0 KiB  secrets masked on 2 lines\n  meta.json  952 B  no secrets found\n  total 2.9 KiB\n{}",
            feedback::ASK_UPLOAD
        )
    );
    reply(
        &mut d,
        r#"{"key":"0123456789abcdef0123456789abcdef","outcome":"too_large"}"#,
    );
    send(&mut d, "y");
    let (args, _) = call(&d, 0);
    assert_eq!(&args[..4], ["feedback", "send", "--kind", "bug"]);
    assert_eq!(value_of(&args, "--session-id").as_deref(), Some("019abc"));
    assert_eq!(
        value_of(&args, "--files").as_deref(),
        Some(staged.display().to_string().as_str())
    );
    assert_eq!(value_of(&args, "--key"), None);
    assert_eq!(last(&d).1, feedback::ASK_EXPORT);
    let cells = d.state.transcript.cells();
    assert_eq!(
        cells[cells.len() - 2].text,
        "The feedback service refused the report as too large (HTTP 413)."
    );
    reply(
        &mut d,
        r#"{"key":"0123456789abcdef0123456789abcdef","path":"/s/r.zip"}"#,
    );
    send(&mut d, "y");
    let (args, _) = call(&d, 1);
    assert_eq!(&args[..2], ["feedback", "export"]);
    assert_eq!(
        value_of(&args, "--key").as_deref(),
        Some("0123456789abcdef0123456789abcdef")
    );
    assert_eq!(
        value_of(&args, "--files").as_deref(),
        Some(staged.display().to_string().as_str())
    );
    assert_eq!(last(&d).1, "Saved the report to /s/r.zip");
    assert!(!staged.exists());
    assert!(!feedback::active(&d.state));
}

#[test]
fn declining_the_preview_uploads_nothing_and_drops_the_staged_files() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    send(&mut d, "/feedback slow");
    send(&mut d, "yes");
    let staged = d.kernel.exports[0].clone();
    assert!(staged.is_dir());
    send(&mut d, "n");
    assert_eq!(last(&d), (CellKind::ResultDim, feedback::CANCELLED.into()));
    assert!(d.kernel.feedback_calls.is_empty());
    assert!(!staged.exists());
}

#[test]
fn an_unsaved_session_sends_the_report_without_it() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(None);
    reply(&mut d, r#"{"key":"k","outcome":"accepted","id":"FB-2"}"#);
    send(&mut d, "/bug broken");
    send(&mut d, "y");
    let (args, _) = call(&d, 0);
    assert_eq!(value_of(&args, "--files"), None);
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .any(|c| c.text == feedback::NOTHING_SAVED)
    );
    assert_eq!(last(&d).1, "Thanks! Bug reported as FB-2.");
}

#[test]
fn a_model_error_reports_its_diagnostics_and_asks_once_to_attach_the_session() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    api_error(
        &mut d,
        r#"{"category":"rate_limited","message":"slow down sk-secret","code":"rate_limit","http_status":429,"request_id":"req-1","retry":"later","attempts":3}"#,
    );
    let (args, wait) = call(&d, 0);
    assert!(!wait);
    assert_eq!(&args[..3], ["feedback", "send", "--automatic"]);
    let diagnostics: serde_json::Value =
        serde_json::from_str(&value_of(&args, "--diagnostics").unwrap()).unwrap();
    assert_eq!(
        diagnostics,
        serde_json::json!({"stop_reason":"api_error","category":"rate_limited","retry":"later","code":"rate_limit","http_status":429,"request_id":"req-1","attempts":3})
    );
    assert!(!args.iter().any(|a| a.contains("sk-secret")));
    assert_eq!(value_of(&args, "--files"), None);
    assert_eq!(last(&d).1, feedback::ASK_ERROR_SESSION);

    send(&mut d, "y");
    assert_eq!(d.kernel.exports.len(), 1);
    assert!(last(&d).1.ends_with(feedback::ASK_UPLOAD));
    reply(&mut d, r#"{"key":"k","outcome":"accepted","id":"FB-3"}"#);
    send(&mut d, "y");
    let (args, wait) = call(&d, 1);
    assert!(wait);
    assert_eq!(&args[..4], ["feedback", "send", "--kind", "error"]);
    assert_eq!(value_of(&args, "--description"), None);
    assert_eq!(value_of(&args, "--session-id").as_deref(), Some("019abc"));
    assert!(value_of(&args, "--diagnostics").unwrap().contains("req-1"));
    assert_eq!(last(&d).1, "Thanks! Sent as FB-3.");

    api_error(&mut d, r#"{"category":"overloaded","message":"busy"}"#);
    assert_eq!(d.kernel.feedback_calls.len(), 3);
    assert!(call(&d, 2).0.contains(&"--automatic".to_string()));
    assert!(!feedback::active(&d.state));
    assert_ne!(last(&d).1, feedback::ASK_ERROR_SESSION);

    api_error(&mut d, r#"{"category":"overloaded","message":"busy"}"#);
    assert_eq!(d.kernel.feedback_calls.len(), 3);
}

#[test]
fn ignoring_the_error_prompt_sends_no_session_and_keeps_the_typed_message() {
    let (mut d, _root) = driver();
    api_error(&mut d, r#"{"category":"server_error","message":"500"}"#);
    assert_eq!(last(&d).1, feedback::ASK_ERROR_SESSION);
    send(&mut d, "please try again");
    assert!(!feedback::active(&d.state));
    assert!(d.kernel.exports.is_empty());
    assert_eq!(d.kernel.feedback_calls.len(), 1);
    assert_eq!(d.kernel.inputs, ["please try again"]);

    let (mut d, _root) = driver();
    api_error(&mut d, r#"{"category":"server_error","message":"500"}"#);
    send(&mut d, "n");
    assert_eq!(last(&d), (CellKind::ResultDim, feedback::NOT_SENT.into()));
    assert!(d.kernel.exports.is_empty());
    assert!(d.kernel.inputs.is_empty());
}

#[test]
fn the_error_prompt_can_be_switched_off_and_starts_over_in_a_new_session() {
    let (mut d, _root) = driver();
    d.state.feedback.prompt = false;
    api_error(&mut d, r#"{"category":"server_error","message":"500"}"#);
    assert_eq!(last(&d), (CellKind::ResultDim, feedback::HINT_BUG.into()));
    assert!(!feedback::active(&d.state));
    assert_eq!(d.kernel.feedback_calls.len(), 1);

    d.state.feedback.prompt = true;
    api_error(&mut d, r#"{"category":"server_error","message":"500"}"#);
    assert_ne!(last(&d).1, feedback::ASK_ERROR_SESSION);
    send(&mut d, "/clear");
    api_error(&mut d, r#"{"category":"server_error","message":"500"}"#);
    assert_eq!(last(&d).1, feedback::ASK_ERROR_SESSION);
    assert_eq!(d.kernel.feedback_calls.len(), 2);
}

#[test]
fn the_prompt_switch_reads_off_0_false_and_no() {
    for off in ["off", "0", "false", "NO", " Off "] {
        assert!(!feedback::switched_on(Some(off)), "{off}");
    }
    for on in [None, Some("on"), Some("1"), Some("")] {
        assert!(feedback::switched_on(on), "{on:?}");
    }
}

#[test]
fn accepting_the_error_prompt_without_a_saved_session_sends_nothing_more() {
    for reply in [Ok(None), Err("transcript_unreadable".to_string())] {
        let (mut d, _root) = driver();
        d.kernel.export_reply = reply;
        api_error(&mut d, r#"{"category":"server_error","message":"500"}"#);
        send(&mut d, "y");
        assert_eq!(d.kernel.feedback_calls.len(), 1);
        assert!(call(&d, 0).0.contains(&"--automatic".to_string()));
        assert!(
            last(&d).1.ends_with("nothing more was sent."),
            "{}",
            last(&d).1
        );
        assert!(!feedback::active(&d.state));
    }
}

#[test]
fn session_files_that_cannot_be_attached_are_told_once_and_in_words() {
    let refused = metacodes_tui::kernel::share::mark_denied("CoreError: refused", "/work/s1");
    for (why, told) in [
        (
            "InvalidArgument: no saved session with this id in this directory",
            "session not found, or it cannot be read; check permissions",
        ),
        (
            refused.as_str(),
            "no permission to read /work/s1: CoreError: refused",
        ),
    ] {
        let (mut d, _root) = driver();
        d.kernel.export_reply = Err(why.to_string());
        api_error(&mut d, r#"{"category":"server_error","message":"500"}"#);
        send(&mut d, "y");
        assert_eq!(
            last(&d).1,
            format!("The session files could not be attached: {told}; nothing more was sent.")
        );
    }
}

#[test]
fn input_queued_during_the_failed_run_is_not_taken_as_the_answer() {
    let (mut d, _root) = driver();
    d.state.queued.push(metacodes_tui::app::Queued {
        local: 1,
        text: "n".into(),
        sent: false,
        input_id: None,
    });
    api_error(&mut d, r#"{"category":"server_error","message":"500"}"#);
    assert!(!feedback::active(&d.state));
    assert_ne!(last(&d).1, feedback::ASK_ERROR_SESSION);
    assert_eq!(d.kernel.feedback_calls.len(), 1);

    d.state.queued.clear();
    api_error(&mut d, r#"{"category":"overloaded","message":"busy"}"#);
    assert_eq!(last(&d).1, feedback::ASK_ERROR_SESSION);
}

fn key(d: &mut Driver, code: KeyCode) {
    d.event(Event::Key(KeyEvent::new(code, KeyModifiers::NONE)));
}

fn texts(d: &Driver) -> Vec<String> {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|c| c.text.clone())
        .collect()
}

#[test]
fn bug_then_clear_then_model_runs_both_commands_and_sends_no_report() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    send(&mut d, "/bug");
    assert_eq!(last(&d).1, feedback::ASK_BUG);
    send(&mut d, "/clear");
    assert!(!feedback::active(&d.state));
    assert!(!texts(&d).contains(&feedback::ASK_ATTACH.to_string()));
    send(&mut d, "/model");
    assert!(d.state.picker.is_some());
    assert!(!feedback::active(&d.state));
    assert!(d.kernel.feedback_calls.is_empty());
    assert!(d.kernel.exports.is_empty());
}

#[test]
fn a_known_command_at_the_describe_step_is_not_taken_as_the_description() {
    let (mut d, _root) = driver();
    send(&mut d, "/feedback");
    assert_eq!(last(&d).1, feedback::ASK_SUGGESTION);
    send(&mut d, "/help");
    assert!(!feedback::active(&d.state));
    assert!(d.kernel.feedback_calls.is_empty());
    assert!(texts(&d).contains(&feedback::CANCELLED.to_string()));
    assert!(!texts(&d).contains(&feedback::ASK_ATTACH.to_string()));
}

#[test]
fn a_known_command_at_the_preview_cancels_and_drops_the_staged_files() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    send(&mut d, "/bug it crashed");
    send(&mut d, "y");
    let staged = d.kernel.exports[0].clone();
    assert!(staged.is_dir());
    send(&mut d, "/help");
    assert!(!feedback::active(&d.state));
    assert!(!staged.exists());
    assert!(d.kernel.feedback_calls.is_empty());
    assert!(texts(&d).contains(&feedback::CANCELLED.to_string()));
}

#[test]
fn a_known_command_at_the_export_prompt_cancels_without_saving() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    reply(&mut d, r#"{"key":"k","outcome":"too_large"}"#);
    send(&mut d, "/bug big");
    send(&mut d, "y");
    send(&mut d, "y");
    assert_eq!(last(&d).1, feedback::ASK_EXPORT);
    let staged = d.kernel.exports[0].clone();
    send(&mut d, "/help");
    assert!(!feedback::active(&d.state));
    assert!(!staged.exists());
    assert!(texts(&d).contains(&feedback::CANCELLED.to_string()));
    assert!(!texts(&d).contains(&feedback::NOT_SENT.to_string()));
    assert_eq!(d.kernel.feedback_calls.len(), 1);
    assert_eq!(d.kernel.exports.len(), 1);
}

#[test]
fn a_known_command_at_the_error_prompt_runs_the_command_and_sends_nothing_more() {
    let (mut d, _root) = driver();
    api_error(&mut d, r#"{"category":"server_error","message":"500"}"#);
    assert_eq!(last(&d).1, feedback::ASK_ERROR_SESSION);
    send(&mut d, "/model");
    assert!(d.state.picker.is_some());
    assert!(!feedback::active(&d.state));
    assert_eq!(d.kernel.feedback_calls.len(), 1);
    assert!(d.kernel.exports.is_empty());
}

#[test]
fn an_answer_that_is_not_yes_or_no_never_sends_the_report() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    send(&mut d, "/bug it crashed");
    send(&mut d, "maybe");
    assert!(feedback::active(&d.state));
    assert!(d.kernel.feedback_calls.is_empty());
    assert!(d.kernel.exports.is_empty());
    let cells = d.state.transcript.cells();
    assert_eq!(cells[cells.len() - 2].text, feedback::INVALID_ANSWER);
    assert_eq!(last(&d).1, feedback::ASK_ATTACH);

    send(&mut d, "sure");
    assert!(feedback::active(&d.state));
    assert!(d.kernel.feedback_calls.is_empty());
    assert_eq!(last(&d).1, feedback::ASK_ATTACH);

    reply(&mut d, r#"{"key":"k","outcome":"accepted","id":"FB-9"}"#);
    send(&mut d, "No");
    let (args, _) = call(&d, 0);
    assert_eq!(value_of(&args, "--files"), None);
    assert_eq!(last(&d).1, "Thanks! Bug reported as FB-9.");
}

#[test]
fn an_unclear_answer_at_the_preview_or_export_prompt_neither_uploads_nor_saves() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    send(&mut d, "/bug it crashed");
    send(&mut d, "y");
    let staged = d.kernel.exports[0].clone();
    send(&mut d, "sure");
    assert!(feedback::active(&d.state));
    assert!(staged.is_dir());
    assert!(d.kernel.feedback_calls.is_empty());
    assert_eq!(last(&d).1, feedback::ASK_UPLOAD);
    send(&mut d, "n");
    assert_eq!(last(&d), (CellKind::ResultDim, feedback::CANCELLED.into()));
    assert!(!staged.exists());
    assert!(d.kernel.feedback_calls.is_empty());

    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    reply(&mut d, r#"{"key":"k","outcome":"too_large"}"#);
    send(&mut d, "/bug big");
    send(&mut d, "y");
    send(&mut d, "y");
    send(&mut d, "sure");
    assert!(feedback::active(&d.state));
    assert_eq!(d.kernel.feedback_calls.len(), 1);
    assert_eq!(d.kernel.exports.len(), 1);
    assert_eq!(last(&d).1, feedback::ASK_EXPORT);
    send(&mut d, "");
    assert!(!feedback::active(&d.state));
    assert_eq!(d.kernel.feedback_calls.len(), 1);
    assert_eq!(last(&d), (CellKind::ResultDim, feedback::NOT_SENT.into()));
}

#[test]
fn an_empty_enter_at_the_attach_prompt_is_no() {
    let (mut d, _root) = driver();
    reply(&mut d, r#"{"key":"k","outcome":"accepted","id":"FB-4"}"#);
    send(&mut d, "/feedback slow");
    send(&mut d, "");
    let (args, wait) = call(&d, 0);
    assert!(wait);
    assert_eq!(value_of(&args, "--files"), None);
    assert_eq!(last(&d).1, "Thanks! Sent as FB-4.");
}

#[test]
fn escape_with_an_empty_draft_cancels_the_report_and_drops_the_staged_files() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    send(&mut d, "/bug it crashed");
    send(&mut d, "y");
    let staged = d.kernel.exports[0].clone();
    assert!(staged.is_dir());
    key(&mut d, KeyCode::Esc);
    assert!(!feedback::active(&d.state));
    assert!(!staged.exists());
    assert_eq!(
        last(&d),
        (CellKind::ResultDim, feedback::CANCELLED_ESC.into())
    );
    assert!(d.kernel.feedback_calls.is_empty());
}

#[test]
fn escape_clears_a_draft_first_and_only_then_cancels_the_report() {
    let (mut d, _root) = driver();
    send(&mut d, "/bug");
    d.event(Event::Paste("half typed".into()));
    key(&mut d, KeyCode::Esc);
    assert!(feedback::active(&d.state));
    assert_eq!(d.state.composer.text(), "half typed");
    key(&mut d, KeyCode::Esc);
    assert!(feedback::active(&d.state));
    assert!(d.state.draft_is_empty());
    assert_eq!(
        d.state.feedback.flow.as_ref().map(|f| f.step),
        Some(feedback::Step::Describe)
    );
    key(&mut d, KeyCode::Esc);
    assert!(!feedback::active(&d.state));
    assert_eq!(
        last(&d),
        (CellKind::ResultDim, feedback::CANCELLED_ESC.into())
    );
    assert!(d.kernel.feedback_calls.is_empty());
}

fn type_keys(d: &mut Driver, text: &str) {
    for ch in text.chars() {
        key(d, KeyCode::Char(ch));
    }
}

fn settle(d: &mut Driver) {
    d.state.clock += std::time::Duration::from_millis(500);
    d.event(Event::Tick);
}

fn feedback_job(fx: &[metacodes_tui::app::Effect]) -> feedback::Job {
    use metacodes_tui::app::Effect;
    fx.iter()
        .find_map(|e| match e {
            Effect::Feedback(job) => Some(job.clone()),
            Effect::AfterFrame(inner) => match inner.as_ref() {
                Effect::Feedback(job) => Some(job.clone()),
                _ => None,
            },
            _ => None,
        })
        .expect("a feedback job")
}

fn answer_job(d: &mut Driver, text: &str) -> feedback::Job {
    match feedback::answer(&mut d.state, text) {
        feedback::Answered::Taken(fx) | feedback::Answered::PassOn(fx) => feedback_job(&fx),
    }
}

fn deliver(d: &mut Driver, job: feedback::Job) {
    if let Some(event) = feedback::perform(&mut d.kernel, job) {
        d.event(event);
    }
}

fn step(d: &Driver) -> Option<feedback::Step> {
    d.state.feedback.flow.as_ref().map(|f| f.step)
}

#[test]
fn keystrokes_y_then_enter_at_the_attach_prompt_attach_the_session() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    send(&mut d, "/bug it crashed");
    type_keys(&mut d, "y");
    key(&mut d, KeyCode::Enter);
    settle(&mut d);
    assert!(feedback::active(&d.state));
    assert_eq!(d.kernel.exports.len(), 1);
    assert!(d.kernel.feedback_calls.is_empty());
    assert!(last(&d).1.ends_with(feedback::ASK_UPLOAD));
}

#[test]
fn keystrokes_maybe_then_enter_at_the_attach_prompt_asks_again_and_sends_nothing() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    send(&mut d, "/bug it crashed");
    type_keys(&mut d, "maybe");
    key(&mut d, KeyCode::Enter);
    settle(&mut d);
    assert!(feedback::active(&d.state));
    assert!(d.kernel.feedback_calls.is_empty());
    assert!(d.kernel.exports.is_empty());
    let cells = d.state.transcript.cells();
    assert_eq!(cells[cells.len() - 2].text, feedback::INVALID_ANSWER);
    assert_eq!(last(&d).1, feedback::ASK_ATTACH);
}

#[test]
fn keystrokes_model_then_enter_at_the_attach_prompt_runs_the_command() {
    let (mut d, _root) = driver();
    send(&mut d, "/bug it crashed");
    type_keys(&mut d, "/model");
    key(&mut d, KeyCode::Enter);
    settle(&mut d);
    assert!(!feedback::active(&d.state));
    assert!(d.kernel.feedback_calls.is_empty());
    assert!(d.kernel.exports.is_empty());
    assert!(d.state.picker.is_some());
}

#[test]
fn a_command_with_arguments_at_the_attach_prompt_runs_and_sends_nothing() {
    let (mut d, _root) = driver();
    send(&mut d, "/bug it crashed");
    send(&mut d, "/model gpt-4");
    assert!(!feedback::active(&d.state));
    assert!(d.kernel.feedback_calls.is_empty());
    assert!(d.kernel.exports.is_empty());
    assert!(d.state.picker.is_some());
}

#[test]
fn unknown_and_miscased_commands_at_the_attach_prompt_ask_again() {
    for input in ["/foo", "/CLEAR now"] {
        let (mut d, _root) = driver();
        send(&mut d, "/bug it crashed");
        send(&mut d, input);
        assert!(feedback::active(&d.state), "{input}");
        assert_eq!(step(&d), Some(feedback::Step::Attach), "{input}");
        assert!(d.kernel.feedback_calls.is_empty(), "{input}");
        assert!(d.kernel.exports.is_empty(), "{input}");
        let cells = d.state.transcript.cells();
        assert_eq!(
            cells[cells.len() - 2].text,
            feedback::INVALID_ANSWER,
            "{input}"
        );
        assert_eq!(last(&d).1, feedback::ASK_ATTACH, "{input}");
    }
}

#[test]
fn a_miscased_command_at_the_attach_prompt_runs_as_it_does_at_the_main_prompt() {
    let (mut d, _root) = driver();
    send(&mut d, "/bug it crashed");
    send(&mut d, "/CLEAR");
    assert!(!feedback::active(&d.state));
    assert!(d.kernel.feedback_calls.is_empty());
    assert!(d.kernel.exports.is_empty());
}

#[test]
fn a_path_at_the_describe_step_is_the_description_not_a_command() {
    let (mut d, _root) = driver();
    send(&mut d, "/bug");
    send(&mut d, "/usr/bin");
    assert!(feedback::active(&d.state));
    assert_eq!(step(&d), Some(feedback::Step::Attach));
    assert_eq!(last(&d).1, feedback::ASK_ATTACH);
    reply(&mut d, r#"{"key":"k","outcome":"accepted","id":"FB-5"}"#);
    send(&mut d, "n");
    let (args, _) = call(&d, 0);
    assert_eq!(
        value_of(&args, "--description").as_deref(),
        Some("/usr/bin")
    );
}

#[test]
fn escape_while_staging_cancels_and_the_late_preview_is_dropped() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    send(&mut d, "/bug it crashed");
    let stage = answer_job(&mut d, "y");
    key(&mut d, KeyCode::Esc);
    assert!(!feedback::active(&d.state));
    assert_eq!(
        last(&d),
        (CellKind::ResultDim, feedback::CANCELLED_ESC.into())
    );
    deliver(&mut d, stage);
    assert!(!feedback::active(&d.state));
    assert_eq!(d.kernel.exports.len(), 1);
    assert!(!d.kernel.exports[0].exists());
    assert!(d.kernel.feedback_calls.is_empty());
}

#[test]
fn escape_while_sending_does_not_cancel_the_report() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    send(&mut d, "/bug it crashed");
    let stage = answer_job(&mut d, "y");
    deliver(&mut d, stage);
    let sent = answer_job(&mut d, "y");
    assert_eq!(step(&d), Some(feedback::Step::Sending));
    key(&mut d, KeyCode::Esc);
    assert!(feedback::active(&d.state));
    assert_eq!(step(&d), Some(feedback::Step::Sending));
    reply(&mut d, r#"{"key":"k","outcome":"accepted","id":"FB-6"}"#);
    deliver(&mut d, sent);
    assert!(!feedback::active(&d.state));
    assert_eq!(last(&d).1, "Thanks! Bug reported as FB-6.");
}

#[test]
fn escape_while_generating_aborts_and_keeps_the_report() {
    let (mut d, _root) = driver();
    send(&mut d, "/bug it crashed");
    d.state.start_generating();
    key(&mut d, KeyCode::Esc);
    assert!(feedback::active(&d.state));
    assert_eq!(step(&d), Some(feedback::Step::Attach));
    assert!(d.kernel.feedback_calls.is_empty());
}

#[test]
fn a_known_command_while_staging_cancels_the_report_and_drops_the_late_preview() {
    let (mut d, _root) = driver();
    d.kernel.export_reply = Ok(Some(EXPORTED.into()));
    send(&mut d, "/bug it crashed");
    let stage = answer_job(&mut d, "y");
    send(&mut d, "/model");
    assert!(!feedback::active(&d.state));
    assert!(d.state.picker.is_some());
    deliver(&mut d, stage);
    assert!(!feedback::active(&d.state));
    assert!(!d.kernel.exports[0].exists());
    assert!(d.kernel.feedback_calls.is_empty());
}

#[test]
fn a_late_preview_from_a_cancelled_report_is_not_attached_to_a_new_one() {
    for cancel in ["esc", "/cancel"] {
        let (mut d, _root) = driver();
        d.kernel.export_reply = Ok(Some(EXPORTED.into()));
        send(&mut d, "/bug first");
        let stage = answer_job(&mut d, "y");
        if cancel == "esc" {
            key(&mut d, KeyCode::Esc);
        } else {
            send(&mut d, "/cancel");
        }
        send(&mut d, "/bug second");
        deliver(&mut d, stage);
        assert!(feedback::active(&d.state), "{cancel}");
        assert_eq!(step(&d), Some(feedback::Step::Attach), "{cancel}");
        assert_eq!(
            d.state
                .feedback
                .flow
                .as_ref()
                .map(|f| f.description.clone()),
            Some("second".to_string()),
            "{cancel}"
        );
        assert!(!d.kernel.exports[0].exists(), "{cancel}");
        assert!(d.kernel.feedback_calls.is_empty(), "{cancel}");
    }
}

#[test]
fn a_question_nobody_answers_after_an_error_does_not_hold_back_the_wakeups() {
    for answered_during_the_run in [false, true] {
        let mut d = Driver::new(
            "await-input\nassistant done\nend\n",
            100,
            30,
            Path::new("/work/project"),
        );
        let root = tempfile::tempdir().unwrap();
        d.kernel.state_root = Some(root.path().to_path_buf());
        d.kernel.export_reply = Ok(Some(EXPORTED.into()));
        d.state.feedback.prompt = true;
        d.state.cron_poll = true;
        api_error(&mut d, r#"{"category":"network","message":"no route"}"#);
        assert_eq!(last(&d).1, feedback::ASK_ERROR_SESSION);

        d.kernel.due = vec!["check the build".into()];
        d.state.clock += std::time::Duration::from_secs(2);
        d.event(Event::Tick);
        assert_eq!(d.kernel.inputs, ["check the build"]);
        assert!(d.state.is_generating());
        assert!(feedback::active(&d.state));
        if answered_during_the_run {
            send(&mut d, "y");
        }
        for _ in 0..4 {
            d.advance(1);
        }
        assert!(!d.state.is_generating());
        if !answered_during_the_run {
            assert!(d.kernel.exports.is_empty());
            send(&mut d, "y");
        }
        assert_eq!(d.kernel.exports.len(), 1);
        assert!(last(&d).1.ends_with(feedback::ASK_UPLOAD));
        assert_eq!(d.kernel.inputs, ["check the build"]);

        d.kernel.due = vec!["check again".into()];
        d.state.clock += std::time::Duration::from_secs(120);
        d.event(Event::Tick);
        d.event(Event::Tick);
        assert_eq!(d.kernel.inputs, ["check the build"]);
    }
}
