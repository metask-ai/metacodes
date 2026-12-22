#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::Gate;
use kernel_support::Inbox;
use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Call;
use metacodes_tui::kernel::CompactOutcome;
use metacodes_tui::kernel::CompactReport;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::Reply;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::event::SavedMessage;
use metacodes_tui::kernel::real::RealKernel;

const TURNS: usize = 6;

fn ended(inbox: &mut Inbox) {
    let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_))) else {
        unreachable!()
    };
    assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
}

fn compacted(inbox: &mut Inbox) -> Result<CompactReport, String> {
    let KernelMsg::Compacted(outcome) = inbox.wait_for(|m| matches!(m, KernelMsg::Compacted(_)))
    else {
        unreachable!()
    };
    outcome
}

fn messages(kernel: &mut RealKernel) -> Vec<SavedMessage> {
    match kernel.call(&Call::Conversation).expect("conversation") {
        Reply::Messages(m) => m,
        other => panic!("{other:?}"),
    }
}

fn long_question() -> String {
    (0..120)
        .map(|i| format!("line {i} of an early message that is long enough to be worth compacting"))
        .collect::<Vec<_>>()
        .join("\n")
}

fn turns(first: usize) -> Vec<Step> {
    let mut steps: Vec<Step> = (first..first + TURNS)
        .map(|i| Step::Text(format!("ANSWER-{i}")))
        .collect();
    steps[TURNS - 1] = Step::Usage(120_000, format!("ANSWER-{}", first + TURNS - 1));
    steps
}

fn converse(kernel: &mut RealKernel, inbox: &mut Inbox) {
    for i in 0..TURNS {
        let text = if i == 0 {
            long_question()
        } else {
            format!("question {i}")
        };
        kernel.run_input(&text).expect("run");
        ended(inbox);
    }
}

fn held_summary(gate: &Gate, then: Step) -> Step {
    Step::Gated(gate.clone(), Box::new(then))
}

#[test]
fn compact_returns_while_the_summary_request_is_held_and_abort_keeps_the_conversation() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let gate = Gate::new();
        let mut steps = turns(0);
        steps.push(held_summary(&gate, Step::Text("SUMMARY".into())));
        let provider = MockProvider::start(steps);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        converse(&mut kernel, &mut inbox);
        let before = messages(&mut kernel);
        assert_eq!(kernel.call(&Call::Compact), Ok(Reply::Done));
        gate.wait_arrived();
        assert!(!gate.released());
        assert_eq!(
            kernel.run_input("while compacting"),
            Err("Busy".to_string())
        );
        kernel.abort();
        let report = compacted(&mut inbox).expect("compact");
        assert_eq!(report.outcome, CompactOutcome::Aborted, "{report:?}");
        assert!(!gate.released());
        kernel.compact_finished();
        assert_eq!(messages(&mut kernel), before);
        kernel
            .run_input("after the abort")
            .expect("run after abort");
        ended(&mut inbox);
        let after = provider.bodies().last().unwrap().to_string();
        assert!(after.contains("line 0 of an early message"), "{after}");
        for i in 0..TURNS {
            assert!(after.contains(&format!("ANSWER-{i}")), "{after}");
        }
        assert!(after.contains("after the abort"), "{after}");
    });
}

#[test]
fn an_abort_sent_as_the_compaction_starts_is_not_lost() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let gate = Gate::new();
        let mut steps = turns(0);
        steps.push(held_summary(&gate, Step::Text("SUMMARY".into())));
        let provider = MockProvider::start(steps);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        converse(&mut kernel, &mut inbox);
        let before = messages(&mut kernel);
        assert_eq!(kernel.call(&Call::Compact), Ok(Reply::Done));
        kernel.abort();
        let report = compacted(&mut inbox).expect("compact");
        assert_eq!(report.outcome, CompactOutcome::Aborted, "{report:?}");
        assert!(!gate.released());
        kernel.compact_finished();
        assert_eq!(messages(&mut kernel), before);
    });
}

#[test]
fn dropping_the_kernel_as_the_compaction_starts_does_not_wait_for_the_summary() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let gate = Gate::new();
        let mut steps = turns(0);
        steps.push(held_summary(&gate, Step::Text("SUMMARY".into())));
        let provider = MockProvider::start(steps);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        converse(&mut kernel, &mut inbox);
        assert_eq!(kernel.call(&Call::Compact), Ok(Reply::Done));
        drop(kernel);
        assert!(!gate.released());
        let report = compacted(&mut inbox).expect("compact");
        assert_eq!(report.outcome, CompactOutcome::Aborted, "{report:?}");
    });
}

#[test]
fn dropping_the_kernel_mid_compaction_stops_the_compaction_thread() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let gate = Gate::new();
        let mut steps = turns(0);
        steps.push(held_summary(&gate, Step::Text("SUMMARY".into())));
        let provider = MockProvider::start(steps);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        converse(&mut kernel, &mut inbox);
        assert_eq!(kernel.call(&Call::Compact), Ok(Reply::Done));
        gate.wait_arrived();
        drop(kernel);
        assert!(!gate.released());
        let report = compacted(&mut inbox).expect("compact");
        assert_eq!(report.outcome, CompactOutcome::Aborted, "{report:?}");
    });
}

#[test]
fn a_session_switch_waits_for_the_compaction_and_then_takes_over() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let gate = Gate::new();
        let mut steps = vec![Step::Text("EARLIER".into())];
        steps.extend(turns(1));
        steps.push(held_summary(&gate, Step::Text("SUMMARY".into())));
        let provider = MockProvider::start(steps);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("an earlier session").expect("run");
        ended(&mut inbox);
        let earlier = kernel.session_id().expect("earlier session id");
        kernel.new_session().expect("new session");
        converse(&mut kernel, &mut inbox);
        assert_eq!(kernel.call(&Call::Compact), Ok(Reply::Done));
        gate.wait_arrived();
        assert_eq!(
            kernel.call(&Call::Resume(earlier.clone())),
            Err("Busy".to_string())
        );
        kernel.abort();
        let report = compacted(&mut inbox).expect("compact");
        assert_eq!(report.outcome, CompactOutcome::Aborted, "{report:?}");
        assert!(!gate.released());
        match kernel.call(&Call::Resume(earlier.clone())) {
            Ok(Reply::Messages(m)) => assert!(!m.is_empty()),
            other => panic!("{other:?}"),
        }
        assert_eq!(kernel.session_id().as_deref(), Some(earlier.as_str()));
        kernel
            .run_input("back in the earlier session")
            .expect("run");
        ended(&mut inbox);
    });
}

#[test]
fn a_failed_summary_request_keeps_history_and_says_why() {
    if kernel_support::skip_below_kernel_version(
        (0, 23, 1),
        "a manual compact that keeps history when its summary fails",
    ) {
        return;
    }
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let gate = Gate::new();
        let mut steps = turns(0);
        steps.push(held_summary(
            &gate,
            Step::Status(
                400,
                r#"{"type":"error","error":{"type":"invalid_request_error","message":"summary refused"}}"#
                    .into(),
            ),
        ));
        let provider = MockProvider::start(steps);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        converse(&mut kernel, &mut inbox);
        let before = messages(&mut kernel);
        assert_eq!(kernel.call(&Call::Compact), Ok(Reply::Done));
        gate.wait_arrived();
        gate.open();
        let report = compacted(&mut inbox).expect("compact");
        kernel.compact_finished();
        assert_eq!(report.outcome, CompactOutcome::Aborted, "{report:?}");
        let text = metacodes_tui::app::calls::compact_report(&report);
        assert!(
            text.starts_with("Compaction failed: ") && text.contains("400"),
            "{text}"
        );
        assert!(
            text.ends_with("; history was not changed. Run /compact to try again."),
            "{text}"
        );
        assert_eq!(messages(&mut kernel), before);
        kernel.run_input("after the failed summary").expect("run");
        ended(&mut inbox);
    });
}
