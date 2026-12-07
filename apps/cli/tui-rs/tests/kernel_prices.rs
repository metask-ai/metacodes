#![cfg(feature = "kernel")]

mod kernel_support;

use kernel_support::MockProvider;
use kernel_support::Step;
use metacodes_tui::kernel::Kernel;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::kernel::real::RealKernel;

#[test]
fn the_turn_limit_and_cost_budget_are_read_from_the_startup_environment() {
    use metacodes_tui::kernel::real::RealConfig;
    use metacodes_tui::route::credentials::Env;
    use metacodes_tui::route::start::StartInput;
    let start = |pairs: Vec<(&str, &str)>| {
        let dir = tempfile::tempdir().unwrap();
        let input = StartInput {
            state_root: dir.path().to_path_buf(),
            cwd: dir.path().to_path_buf(),
            flags: Default::default(),
            env: Env::from_pairs(pairs),
            now: 0,
        };
        let config = RealConfig::startup(dir.path().to_path_buf(), dir.path().to_path_buf(), input);
        (config.max_turns, config.cost_budget_usd)
    };
    assert_eq!(
        start(vec![
            ("METACODES_MAX_TURNS", "7"),
            ("METACODES_COST_BUDGET", "0.5")
        ]),
        (7, Some(0.5))
    );
    assert_eq!(start(Vec::new()), (400, None));
    assert_eq!(
        start(vec![
            ("METACODES_MAX_TURNS", "x"),
            ("METACODES_COST_BUDGET", "0")
        ]),
        (400, None)
    );
}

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

#[test]
fn a_cost_budget_from_the_environment_stops_the_run() {
    assert_eq!(
        metacodes_tui::kernel::real::cost_budget_from(Some("0.5")),
        Some(0.5)
    );
    assert_eq!(
        metacodes_tui::kernel::real::cost_budget_from(Some("0")),
        None
    );
    assert_eq!(
        metacodes_tui::kernel::real::cost_budget_from(Some("x")),
        None
    );
    assert_eq!(metacodes_tui::kernel::real::cost_budget_from(None), None);
    assert_eq!(metacodes_tui::kernel::real::max_turns_from(Some("7")), 7);
    assert_eq!(metacodes_tui::kernel::real::max_turns_from(Some("-1")), 400);
    assert_eq!(metacodes_tui::kernel::real::max_turns_from(None), 400);
    kernel_support::run_on_big_stack(|| {
        let sandbox = kernel_support::sandbox();
        let provider = MockProvider::start(vec![
            Step::Tool(
                "Bash".into(),
                serde_json::json!({"command": "true", "description": "noop"}),
            ),
            Step::Tool(
                "Bash".into(),
                serde_json::json!({"command": "true", "description": "noop"}),
            ),
            Step::Text("done".into()),
        ]);
        let (sink, mut inbox) = kernel_support::channel_sink();
        let mut cfg = kernel_support::config(&sandbox, &provider);
        cfg.permission_mode = "bypassPermissions".into();
        cfg.model_prices = vec![metacodes_tui::app::pricing::ModelPrice {
            model: "mock-model".into(),
            rates: metacodes_tui::app::pricing::Rates {
                input_per_mtok: 1.0,
                output_per_mtok: 2.0,
                cache_read_per_mtok: 0.1,
                cache_write_per_mtok: 1.25,
            },
        }];
        cfg.cost_budget_usd = Some(0.000_000_001);
        let mut kernel = RealKernel::start(cfg, sink).expect("start with a budget");
        kernel.run_input("question").expect("run");
        let KernelMsg::RunEnded(end) = inbox.wait_for(|m| matches!(m, KernelMsg::RunEnded(_)))
        else {
            unreachable!()
        };
        assert_eq!(
            end.stop,
            Some(metacodes_tui::kernel::StopReason::Budget),
            "{end:?}"
        );
    });
}
