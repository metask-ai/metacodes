#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::real::RealKernel;

#[test]
fn agent_describe_and_cancel_reach_the_jobs_table() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("hi".into())]);
        let (sink, _inbox) = kernel_support::channel_sink();
        let mut kernel =
            RealKernel::start(kernel_support::config(&sandbox, &provider), sink).expect("start");
        let err = kernel
            .agent_output("no-such-agent")
            .expect_err("unknown agent output");
        assert!(err.contains("no such job"), "{err}");
        let err = kernel
            .cancel_agent("no-such-agent")
            .expect_err("unknown agent");
        assert!(!err.contains("slot missing"), "{err}");
    });
}
