#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::real::RealKernel;

const SESSION_ID: &str = "0123456789abcdef01234567";

#[test]
fn a_saved_session_resumes_with_its_history() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Text("first answer".into()),
            Step::Text("second answer".into()),
        ]);

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.new_session_id = Some(SESSION_ID.into());
        let mut first = RealKernel::start(cfg, sink).expect("start first");
        first.run_input("first question").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
        assert_eq!(first.session_id().as_deref(), Some(SESSION_ID));
        drop(first);

        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.resume_session_id = Some(SESSION_ID.into());
        let mut second = RealKernel::start(cfg, sink).expect("resume");
        second.run_input("second question").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);

        let bodies = provider.bodies();
        assert_eq!(bodies.len(), 2);
        let texts = kernel_support::user_texts(&bodies[1]);
        let pos = |needle: &str| texts.iter().position(|t| t.contains(needle));
        let (q1, a1, q2) = (
            pos("first question"),
            pos("first answer"),
            pos("second question"),
        );
        assert!(q1.is_some() && a1.is_some() && q2.is_some(), "{texts:#?}");
        assert!(q1 < a1 && a1 < q2, "{texts:#?}");

        second.new_session().expect("new session");
        second.run_input("fresh start").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)));
        let texts = kernel_support::user_texts(&provider.bodies()[2]);
        assert!(
            !texts.iter().any(|t| t.contains("first question")),
            "{texts:#?}"
        );
        assert_ne!(second.session_id().as_deref(), Some(SESSION_ID));
    });
}
