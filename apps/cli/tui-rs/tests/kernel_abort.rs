#![cfg(feature = "kernel")]

mod kernel_support;

use std::time::Duration;
use std::time::Instant;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::real::RealKernel;

#[test]
fn abort_stops_a_stalled_stream_and_the_session_runs_again() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Stall("partial answer".into()),
            Step::Text("after the abort".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        kernel.run_input("take your time").expect("run");
        inbox.wait_for(|m| matches!(m, KernelMsg::Event(CoreEvent::TextChunk(_))));
        assert!(kernel.is_running());
        let started = Instant::now();
        kernel.abort();
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Aborted, "{:#?}", inbox.seen);
        assert!(started.elapsed() < Duration::from_secs(5));
        assert!(!kernel.is_running());

        kernel.run_input("again").expect("second run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed, "{:#?}", inbox.seen);
    });
}
