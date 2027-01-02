use std::sync::Arc;
use std::sync::Mutex;

use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::ScriptAction;
use metacodes_tui::kernel::UiRequest;
use metacodes_tui::kernel::UiResponse;
use metacodes_tui::kernel::event::Disposition;
use metacodes_tui::kernel::event::PermissionChoice;
use metacodes_tui::kernel::fake::FakeKernel;
use metacodes_tui::kernel::fake::Pace;
use metacodes_tui::kernel::fake::Script;
use metacodes_tui::kernel::fake::Step;
use metacodes_tui::transcript::Cell;
use metacodes_tui::transcript::CellKind;
use metacodes_tui::transcript::ToolOutcome;
use metacodes_tui::transcript::Transcript;

fn long_transcript(n: usize) -> Transcript {
    let mut t = Transcript::new();
    t.push(CellKind::Assistant, "L000 head");
    for i in 1..=n {
        t.append_to_last(&format!(
            "\nL{i:03} 中文 mixed English 内容，测试阅读位置 reading anchor {i}"
        ));
    }
    t
}

fn top_text(t: &Transcript, width: u16, height: u16) -> String {
    let vp = t.viewport(width, height);
    vp.lines.first().map(|l| l.text.clone()).unwrap_or_default()
}

#[test]
fn anchor_is_width_independent() {
    let mut t = long_transcript(120);
    t.page_up(100, 20);
    t.page_up(100, 20);
    let top = top_text(&t, 100, 20);
    let anchor = t.anchor().unwrap();
    t.append_to_last("\nmore");
    assert!(t.has_unseen());
    assert!(top_text(&t, 60, 20).starts_with(&top[..4]));
    assert_eq!(t.anchor(), Some(anchor));
    assert_eq!(top_text(&t, 100, 20), top);
}

#[test]
fn page_down_back_to_bottom_resumes_following() {
    let mut t = long_transcript(50);
    t.page_up(80, 10);
    assert!(!t.is_following());
    for _ in 0..20 {
        t.page_down(80, 10);
    }
    assert!(t.is_following());
    assert!(!t.has_unseen());
}

#[test]
fn page_up_at_top_stays_at_top() {
    let mut t = long_transcript(5);
    for _ in 0..5 {
        t.page_up(80, 4);
    }
    assert_eq!(top_text(&t, 80, 4), "L000 head");
}

#[test]
fn cell_prefixes_follow_the_zig_scrollback() {
    let mut t = Transcript::new();
    t.push(CellKind::User, "  第一行\n第二行\n");
    t.push(CellKind::Assistant, "回答\n下一行");
    t.push(CellKind::CommandResult, "Goodbye!\nsecond");
    t.push(CellKind::Error, "Error: Boom");
    let mut tool = Cell::tool("t1", "CustomTool", "{}");
    let output: Vec<String> = (1..=12).map(|i| format!("out {i}")).collect();
    tool.tool.as_mut().unwrap().outcome = Some(ToolOutcome {
        content: output.join("\n"),
        is_error: false,
        elapsed_ms: 0,
    });
    t.push_cell(tool);
    let lines = t.plain_lines(40);
    let expected = [
        "❯ 第一行",
        "  第二行",
        "",
        "⏺ 回答",
        "  下一行",
        "",
        "  ⎿  Goodbye!",
        "     second",
        "",
        "Error: Boom",
        "",
        "⏺ CustomTool",
        "  ⎿  out 1",
    ];
    assert_eq!(&lines[..expected.len()], &expected);
    assert_eq!(lines[lines.len() - 2], "     … +2 lines");
}

#[test]
fn user_echo_wraps_with_a_two_column_hanging_indent() {
    let mut t = Transcript::new();
    t.push(CellKind::User, "一二三四五六七八九十一二三四五六七八九十");
    let lines = t.plain_lines(20);
    assert_eq!(lines[0], "❯ 一二三四五六七八九");
    assert_eq!(lines[1], "  十一二三四五六七八");
}

#[test]
fn banner_is_a_box_as_wide_as_the_rule() {
    let mut t = Transcript::new();
    t.push_cell(Cell::banner(
        " metacodes v1.2.3 ",
        &["model line".into(), "/work".into()],
    ));
    let lines = t.plain_lines(30);
    assert_eq!(lines[0], "╭─ metacodes v1.2.3 ────────╮");
    assert_eq!(lines[1], "│  model line               │");
    assert_eq!(lines[3], "╰───────────────────────────╯");
    assert_eq!(lines[0].chars().count(), 29);
}

#[test]
fn empty_assistant_cells_take_no_rows() {
    let mut t = Transcript::new();
    t.push(CellKind::Assistant, "");
    assert!(t.plain_lines(40).is_empty());
}

#[test]
fn core_events_decode_from_tagged_json() {
    assert_eq!(
        CoreEvent::decode(r#"{"text_chunk":"你好"}"#).unwrap(),
        CoreEvent::TextChunk("你好".into())
    );
    match CoreEvent::decode(
        r#"{"output_segment_end":{"index":2,"turn":1,"group":2,"disposition":"discarded","bytes":9}}"#,
    )
    .unwrap()
    {
        CoreEvent::OutputSegmentEnd(end) => {
            assert_eq!(end.disposition, Disposition::Discarded);
            assert_eq!(end.bytes, 9);
        }
        other => panic!("{other:?}"),
    }
    match CoreEvent::decode(
        r#"{"tool_result":{"id":"a","name":"Bash","input":"{}","content":"ok","is_error":true,"elapsed_ms":5,"extra":1}}"#,
    )
    .unwrap()
    {
        CoreEvent::ToolResult(r) => assert!(r.is_error),
        other => panic!("{other:?}"),
    }
    assert_eq!(
        CoreEvent::decode(r#"{"stream_done":{}}"#).unwrap(),
        CoreEvent::StreamDone
    );
    assert_eq!(
        CoreEvent::decode(r#"{"prompt_manifest":{"x":1}}"#).unwrap(),
        CoreEvent::Other("prompt_manifest".into())
    );
    assert_eq!(
        CoreEvent::decode(r#"{"request_overrides_unsent":{"fields":["response_format"],"protocol":"anthropic_messages","message":"Not sent on Anthropic Messages: response_format."}}"#).unwrap(),
        CoreEvent::RequestOverridesUnsent(metacodes_tui::kernel::event::RequestOverridesUnsent {
            fields: vec!["response_format".into()],
            protocol: "anthropic_messages".into(),
            message: "Not sent on Anthropic Messages: response_format.".into(),
        })
    );
    assert!(CoreEvent::decode(r#"{"a":1,"b":2}"#).is_err());
    assert!(CoreEvent::decode("[]").is_err());
}

#[test]
fn ui_requests_decode_and_responses_encode() {
    let perm = UiRequest::decode(
        r#"{"type":"permission","request_id":"r1","session_id":"s","run_id":1,"tool_call_id":"t","hard_to_undo":true,"tool":{"namespace":"builtin","name":"Bash","binding":""},"canonical_arguments_digest":"d","policy_generation":7,"arguments_json":"{\"command\":\"rm -rf x\"}","responses":["allow_once","deny_once"],"candidate":null}"#,
    )
    .unwrap();
    match perm {
        UiRequest::Permission(p) => {
            assert!(p.hard_to_undo);
            assert_eq!(p.tool.name, "Bash");
            assert_eq!(
                p.responses,
                vec![PermissionChoice::AllowOnce, PermissionChoice::DenyOnce]
            );
        }
        other => panic!("{other:?}"),
    }
    let ask = UiRequest::decode(
        r#"{"ask_question":[{"question":"Which?","header":"Pick","multi":false,"options":[{"label":"A","description":"","preview":""}]}]}"#,
    )
    .unwrap();
    assert!(matches!(ask, UiRequest::AskQuestion(q) if q[0].options[0].label == "A"));

    let answer = UiResponse::Answers(vec![vec!["A".into()], vec!["x".into(), "y".into()]]);
    assert_eq!(
        answer.encode().unwrap(),
        r#"{"answers":[{"values":["A"]},{"values":["x","y"]}]}"#
    );
    let permission = UiResponse::Permission {
        choice: PermissionChoice::DenySession,
        request_id: "r1".into(),
        policy_generation: 7,
        rule_id: Some("rule".into()),
    };
    let value: serde_json::Value = serde_json::from_str(&permission.encode().unwrap()).unwrap();
    assert_eq!(value["permission"], "deny_session");
    assert_eq!(value["request_id"], "r1");
    assert_eq!(value["policy_generation"], 7);
    assert_eq!(value["rule_id"], "rule");
    assert_eq!(UiResponse::Unavailable.encode(), None);
}

#[test]
fn script_parses_escapes_and_rejects_unknown_steps() {
    let script = Script::parse("assistant a\\nb\\\\c\n# note\nstream x\npace instant\n").unwrap();
    assert_eq!(script.steps.len(), 2);
    assert_eq!(script.steps[0], Step::Segment("a\nb\\c".into()));
    assert_eq!(script.pace, Some(Pace::Instant));
    assert!(Script::parse("bogus line\n").is_err());
    assert!(Script::parse("usage 1\n").is_err());
}

fn collect(script: &str, pace: Pace) -> (FakeKernel, Arc<Mutex<Vec<KernelMsg>>>) {
    let inbox = Arc::new(Mutex::new(Vec::new()));
    let sink = inbox.clone();
    let kernel = FakeKernel::new(
        Script::parse(script).unwrap(),
        pace,
        Arc::new(move |m| sink.lock().unwrap().push(m)),
    );
    (kernel, inbox)
}

#[test]
fn fake_kernel_waits_for_input_and_answers() {
    let (mut k, inbox) = collect(
        "await-input\nassistant hi\npermission Bash {}\nresult done\nend\n",
        Pace::Instant,
    );
    assert!(inbox.lock().unwrap().is_empty());
    k.run_input("go").unwrap();
    let msgs = std::mem::take(&mut *inbox.lock().unwrap());
    assert!(matches!(
        msgs.last(),
        Some(KernelMsg::UiRequest(UiRequest::Permission(_)))
    ));
    assert!(msgs.contains(&KernelMsg::Event(CoreEvent::TextChunk("hi".into()))));
    k.answer(UiResponse::Unavailable);
    let msgs = std::mem::take(&mut *inbox.lock().unwrap());
    assert!(
        matches!(msgs.last(), Some(KernelMsg::RunEnded(e)) if e.outcome == RunOutcome::Completed)
    );
}

#[test]
fn fake_kernel_without_steps_ends_the_run_at_once() {
    let (mut k, inbox) = collect("", Pace::Manual);
    k.run_input("hi").unwrap();
    assert!(matches!(
        inbox.lock().unwrap().last(),
        Some(KernelMsg::RunEnded(e)) if e.outcome == RunOutcome::Completed
    ));
}

#[test]
fn fake_kernel_abort_closes_the_segment_and_skips_to_the_next_turn() {
    let (mut k, inbox) = collect("user a\nassistant x\nstream y\nuser b\n", Pace::Manual);
    k.debug_advance();
    k.run_input("a").unwrap();
    k.debug_advance();
    k.abort();
    let msgs = std::mem::take(&mut *inbox.lock().unwrap());
    assert!(msgs.iter().any(|m| matches!(
        m,
        KernelMsg::Event(CoreEvent::OutputSegmentEnd(e)) if e.disposition == Disposition::Partial
    )));
    assert!(
        matches!(msgs.last(), Some(KernelMsg::RunEnded(e)) if e.outcome == RunOutcome::Aborted)
    );
    k.debug_advance();
    assert_eq!(
        inbox.lock().unwrap().last(),
        Some(&KernelMsg::Script(ScriptAction::Submit("b".into())))
    );
}

#[test]
fn manual_fake_kernel_consumes_await_input_it_has_not_reached_yet() {
    let (mut k, inbox) = collect("await-input\nassistant hi\nend\n", Pace::Manual);
    k.run_input("go").unwrap();
    assert_eq!(k.debug_steps(), 1);
    assert!(k.debug_advance());
    assert!(
        inbox
            .lock()
            .unwrap()
            .contains(&KernelMsg::Event(CoreEvent::TextChunk("hi".into())))
    );
}
