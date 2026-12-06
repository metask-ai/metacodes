#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::real::RealKernel;

#[test]
fn configured_model_prices_reach_the_runtime() {
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![Step::Text("priced".into())]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.model_prices = vec![metacodes_tui::app::pricing::ModelPrice {
            model: "mock-model".into(),
            rates: metacodes_tui::app::pricing::Rates {
                input_per_mtok: 1.0,
                output_per_mtok: 2.0,
                cache_read_per_mtok: 0.1,
                cache_write_per_mtok: 1.25,
            },
        }];
        let mut kernel = RealKernel::start(cfg, sink).expect("start with prices");
        kernel.run_input("question").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(end.outcome, RunOutcome::Completed);
    });
}
